--
-- PostgreSQL database dump
--



-- Dumped from database version 17.11
-- Dumped by pg_dump version 19.0

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;

SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA IF NOT EXISTS public;


--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: admin_role; Type: TYPE; Schema: public; Owner: -
--

CREATE TYPE public.admin_role AS ENUM (
    'owner',
    'admin'
);


--
-- Name: product_status; Type: TYPE; Schema: public; Owner: -
--

CREATE TYPE public.product_status AS ENUM (
    'draft',
    'published',
    'hidden'
);


--
-- Name: stock_movement_type; Type: TYPE; Schema: public; Owner: -
--

CREATE TYPE public.stock_movement_type AS ENUM (
    'production',
    'sale',
    'return',
    'adjustment',
    'damaged',
    'reservation',
    'release'
);


--
-- Name: admin_adjust_inventory(uuid, integer, integer, boolean); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_adjust_inventory(p_variant_id uuid, p_quantity_on_hand integer, p_low_stock_threshold integer, p_track_inventory boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_old_quantity integer;
  v_delta integer;
begin
  if not public.is_meiro_admin() then
    raise exception 'Unauthorized';
  end if;

  if p_quantity_on_hand < 0 then
    raise exception 'Quantity cannot be negative';
  end if;

  if p_low_stock_threshold < 0 then
    raise exception 'Low stock threshold cannot be negative';
  end if;

  select quantity_on_hand
  into v_old_quantity
  from public.inventory
  where variant_id = p_variant_id
  for update;

  if not found then
    raise exception 'Inventory row not found';
  end if;

  v_delta := p_quantity_on_hand - v_old_quantity;

  update public.inventory
  set
    quantity_on_hand = p_quantity_on_hand,
    low_stock_threshold = p_low_stock_threshold,
    track_inventory = p_track_inventory,
    updated_at = now()
  where variant_id = p_variant_id;

  if v_delta <> 0 then
    insert into public.stock_movements (
      variant_id,
      quantity_change,
      movement_type,
      reason,
      created_by
    )
    values (
      p_variant_id,
      v_delta,
      'adjustment',
      'Админ тохируулга',
      auth.uid()
    );
  end if;
end;
$$;


--
-- Name: admin_change_product_internal_reference(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_change_product_internal_reference(p_product_id uuid, p_new_reference text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_old_reference text;
  v_new_reference text;
  v_constraint text;
begin
  if not public.is_meiro_admin() then
    raise exception 'Unauthorized';
  end if;

  v_new_reference := upper(trim(p_new_reference));

  if coalesce(v_new_reference, '') = '' then
    raise exception 'Internal reference cannot be empty';
  end if;

  -- Verrouiller le produit et récupérer son ancien code
  select upper(trim(internal_reference))
  into v_old_reference
  from public.products
  where id = p_product_id
  for update;

  if not found then
    raise exception 'Product not found';
  end if;

  -- Rien à faire si le code n'a pas réellement changé
  if v_old_reference = v_new_reference then
    return;
  end if;

  -- Vérifier que le nouveau code produit est disponible
  if exists (
    select 1
    from public.products
    where id <> p_product_id
      and upper(internal_reference) = v_new_reference
  ) then
    raise exception 'Product internal reference already exists';
  end if;

  -- Verrouiller les variantes concernées
  perform id
  from public.product_variants
  where product_id = p_product_id
  for update;

  -- Strip an existing prefix only when it actually matches the stored SKU.
  -- Older variants store their full code without the product reference.
  begin
    update public.product_variants
    set sku = v_new_reference || '-' ||
      case
        when starts_with(upper(trim(sku)), v_old_reference || '-')
          then substring(upper(trim(sku)) from length(v_old_reference) + 2)
        else upper(trim(sku))
      end
    where product_id = p_product_id;
  exception when unique_violation then
    get stacked diagnostics v_constraint = constraint_name;
    if v_constraint = 'product_variants_sku_key' then
      raise exception 'A resulting variant code already exists' using errcode = '23505';
    end if;
    raise;
  end;

  -- Enfin renommer le produit
  update public.products
  set internal_reference = v_new_reference
  where id = p_product_id;

end;
$$;


--
-- Name: admin_delete_product(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_delete_product(p_product_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  if not public.is_meiro_admin() then
    raise exception 'Unauthorized';
  end if;

  -- Verrouiller le produit et le passer en brouillon
  -- avant de supprimer ses images et ses variantes.
  update public.products
  set status = 'draft'
  where id = p_product_id;

  if not found then
    raise exception 'Product not found';
  end if;

  delete from public.stock_movements
  where variant_id in (
    select id
    from public.product_variants
    where product_id = p_product_id
  );

  delete from public.inventory
  where variant_id in (
    select id
    from public.product_variants
    where product_id = p_product_id
  );

  delete from public.product_images
  where product_id = p_product_id;

  delete from public.product_collections
  where product_id = p_product_id;

  delete from public.product_variants
  where product_id = p_product_id;

  delete from public.products
  where id = p_product_id;
end;
$$;


--
-- Name: admin_delete_product_variant(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_delete_product_variant(p_variant_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_product_id uuid;
  v_primary_will_be_removed boolean;
  v_next_image_id uuid;
begin
  if not public.is_meiro_admin() then
    raise exception 'Unauthorized';
  end if;

  -- Récupérer le produit et verrouiller la variante
  select product_id
  into v_product_id
  from public.product_variants
  where id = p_variant_id
  for update;

  if v_product_id is null then
    raise exception 'Variant not found';
  end if;

  -- Verrouiller les images du produit
  perform id
  from public.product_images
  where product_id = v_product_id
  for update;

  -- Vérifier si l'image principale appartient
  -- à la variante que nous allons supprimer
  select exists (
    select 1
    from public.product_images
    where product_id = v_product_id
      and variant_id = p_variant_id
      and is_primary = true
  )
  into v_primary_will_be_removed;

  -- Retirer de la galerie toutes les images
  -- spécifiques à cette variante.
  -- Les lignes MEDIA ne sont PAS supprimées.
  delete from public.product_images
  where variant_id = p_variant_id;

  -- Si l'image principale vient d'être retirée,
  -- choisir une nouvelle principale.
  if v_primary_will_be_removed then

    -- Priorité 1 : première image générale
    select id
    into v_next_image_id
    from public.product_images
    where product_id = v_product_id
      and variant_id is null
    order by display_order asc, created_at asc, id asc
    limit 1;

    -- Priorité 2 : première image restante,
    -- même si elle appartient à une autre variante
    if v_next_image_id is null then
      select id
      into v_next_image_id
      from public.product_images
      where product_id = v_product_id
      order by display_order asc, created_at asc, id asc
      limit 1;
    end if;

    if v_next_image_id is not null then
      update public.product_images
      set is_primary = true
      where id = v_next_image_id;
    end if;
  end if;

  -- Supprimer l'historique de stock
  delete from public.stock_movements
  where variant_id = p_variant_id;

  -- Supprimer le stock
  delete from public.inventory
  where variant_id = p_variant_id;

  -- Enfin supprimer la variante
  delete from public.product_variants
  where id = p_variant_id;

end;
$$;


--
-- Name: admin_remove_product_image(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_remove_product_image(p_image_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_product_id uuid;
  v_was_primary boolean;
  v_next_image_id uuid;
begin
  if not public.is_meiro_admin() then
    raise exception 'Unauthorized';
  end if;

  -- Récupérer et verrouiller l'image
  select product_id, is_primary
  into v_product_id, v_was_primary
  from public.product_images
  where id = p_image_id
  for update;

  if v_product_id is null then
    raise exception 'Product image not found';
  end if;

  -- Verrouiller les autres images du produit
  perform id
  from public.product_images
  where product_id = v_product_id
  for update;

  -- Supprimer uniquement l'association produit ↔ média
  delete from public.product_images
  where id = p_image_id;

  -- Si c'était l'image principale, choisir la première restante.
  -- Peu importe qu'elle soit générale ou liée à une variante.
  if v_was_primary then
    select id
    into v_next_image_id
    from public.product_images
    where product_id = v_product_id
    order by display_order asc, created_at asc, id asc
    limit 1;

    if v_next_image_id is not null then
      update public.product_images
      set is_primary = true
      where id = v_next_image_id;
    end if;
  end if;
end;
$$;


--
-- Name: admin_save_product(uuid, jsonb, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_save_product(p_product_id uuid, p_product jsonb, p_variants jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
declare
  v_product_id uuid;
  v_old_reference text;
  v_new_reference text;
  v_slug text;
  v_status public.product_status;
  v_variant jsonb;
  v_variant_id uuid;
  v_suffix text;
  v_sku text;
  v_seen_skus text[] := array[]::text[];
  v_price integer;
  v_name text;
begin
  if not public.is_meiro_admin() then
    raise exception 'Unauthorized';
  end if;

  if p_product is null
     or p_variants is null
     or jsonb_typeof(p_product) <> 'object'
     or jsonb_typeof(p_variants) <> 'array' then
    raise exception 'Invalid product payload';
  end if;

  v_name := trim(coalesce(p_product->>'name', ''));
  v_new_reference := upper(trim(coalesce(
    p_product->>'internal_reference', ''
  )));
  v_slug := trim(coalesce(p_product->>'slug', ''));

  if v_name = '' or v_new_reference = '' or v_slug = '' then
    raise exception 'Product name, reference and slug are required';
  end if;

  if v_new_reference = '' then
    raise exception 'Invalid product internal reference';
  end if;

  v_status := coalesce(
    (p_product->>'status')::public.product_status,
    'draft'::public.product_status
  );

  if p_product_id is null then
    insert into public.products (
      name, slug, internal_reference, category_id,
      short_description, description, material, dimensions,
      status, featured, display_order,
      custom_order_available, custom_order_note
    )
    values (
      v_name,
      v_slug,
      v_new_reference,
      nullif(p_product->>'category_id', '')::uuid,
      nullif(p_product->>'short_description', ''),
      nullif(p_product->>'description', ''),
      nullif(p_product->>'material', ''),
      nullif(p_product->>'dimensions', ''),
      'draft',
      coalesce((p_product->>'featured')::boolean, false),
      coalesce((p_product->>'display_order')::integer, 0),
      coalesce(
        (p_product->>'custom_order_available')::boolean,
        false
      ),
      nullif(p_product->>'custom_order_note', '')
    )
    returning id into v_product_id;

  else
    v_product_id := p_product_id;

    select upper(trim(internal_reference))
    into v_old_reference
    from public.products
    where id = v_product_id
    for update;

    if not found then
      raise exception 'Product not found';
    end if;

    -- Le produit reste non publié pendant les modifications.
    update public.products
    set status = 'draft'
    where id = v_product_id;

    if v_old_reference is distinct from v_new_reference then
      perform public.admin_change_product_internal_reference(
        v_product_id,
        v_new_reference
      );
    end if;

    update public.products
    set
      name = v_name,
      internal_reference = v_new_reference,
      category_id = nullif(p_product->>'category_id', '')::uuid,
      short_description =
        nullif(p_product->>'short_description', ''),
      description = nullif(p_product->>'description', ''),
      material = nullif(p_product->>'material', ''),
      dimensions = nullif(p_product->>'dimensions', ''),
      featured =
        coalesce((p_product->>'featured')::boolean, false),
      display_order =
        coalesce((p_product->>'display_order')::integer, 0),
      custom_order_available =
        coalesce(
          (p_product->>'custom_order_available')::boolean,
          false
        ),
      custom_order_note =
        nullif(p_product->>'custom_order_note', '')
    where id = v_product_id;

    -- On conserve le slug existant pour ne pas casser les URL.
  end if;

  for v_variant in
    select value
    from jsonb_array_elements(p_variants)
  loop
    if jsonb_typeof(v_variant) <> 'object' then
      raise exception 'Invalid variant payload';
    end if;

    v_variant_id :=
      nullif(v_variant->>'id', '')::uuid;

    -- Les suppressions restent gérées par la fonction existante.
    if coalesce(
      (v_variant->>'_deleted')::boolean,
      false
    ) then
      raise exception
        'Variant deletion is not supported by this save function';
    end if;

    v_suffix := upper(trim(coalesce(
      v_variant->>'sku', ''
    )));
    v_sku := v_new_reference || '-' || v_suffix;
    v_price := (v_variant->>'price')::integer;

    if trim(coalesce(v_variant->>'name', '')) = ''
       or v_suffix = ''
       or v_price is null
       or v_price < 0 then
      raise exception 'Invalid variant name, code or price';
    end if;

    if v_sku = any(v_seen_skus) then
      raise exception 'Duplicate variant code in payload';
    end if;

    v_seen_skus := array_append(v_seen_skus, v_sku);

    if v_variant_id is null then
      insert into public.product_variants (
        product_id, name, color, sku, price, active,
        made_to_order, lead_time_days, display_order
      )
      values (
        v_product_id,
        trim(v_variant->>'name'),
        null,
        v_sku,
        v_price,
        coalesce((v_variant->>'active')::boolean, true),
        coalesce(
          (v_variant->>'made_to_order')::boolean,
          false
        ),
        nullif(v_variant->>'lead_time_days', '')::integer,
        coalesce(
          (v_variant->>'display_order')::integer,
          0
        )
      );

    else
      update public.product_variants
      set
        name = trim(v_variant->>'name'),
        color = null,
        sku = v_sku,
        price = v_price,
        active =
          coalesce((v_variant->>'active')::boolean, true),
        made_to_order =
          coalesce(
            (v_variant->>'made_to_order')::boolean,
            false
          ),
        lead_time_days =
          nullif(v_variant->>'lead_time_days', '')::integer,
        display_order =
          coalesce(
            (v_variant->>'display_order')::integer,
            0
          )
      where id = v_variant_id
        and product_id = v_product_id;

      if not found then
        raise exception
          'Variant not found or does not belong to product';
      end if;
    end if;
  end loop;

  if v_status = 'published'
     and not public.product_is_ready_to_publish(v_product_id)
  then
    raise exception
      'Product is not ready to publish';
  end if;

  update public.products
  set status = v_status
  where id = v_product_id;

  return v_product_id;
end;
$$;


--
-- Name: admin_set_primary_product_image(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.admin_set_primary_product_image(p_image_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_product_id uuid;
begin
  if not public.is_meiro_admin() then
    raise exception 'Unauthorized';
  end if;

  -- Trouver le produit auquel appartient l'image
  select product_id
  into v_product_id
  from public.product_images
  where id = p_image_id
  for update;

  if v_product_id is null then
    raise exception 'Product image not found';
  end if;

  -- Verrouiller les images de ce produit
  perform id
  from public.product_images
  where product_id = v_product_id
  for update;

  -- Retirer l'ancien statut principal
  update public.product_images
  set is_primary = false
  where product_id = v_product_id
    and is_primary = true;

  -- Définir la nouvelle image principale
  update public.product_images
  set is_primary = true
  where id = p_image_id;

end;
$$;


--
-- Name: create_variant_inventory(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_variant_inventory() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin

  insert into public.inventory (
    variant_id,
    quantity_on_hand,
    quantity_reserved,
    low_stock_threshold,
    track_inventory
  )
  values (
    new.id,
    0,
    0,
    2,
    true
  );

  return new;

end;
$$;


--
-- Name: is_meiro_admin(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_meiro_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1
    from public.admin_profiles
    where id = auth.uid()
      and active = true
  );
$$;


--
-- Name: meiro_checkout_preview(jsonb, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.meiro_checkout_preview(p_items jsonb, p_city text DEFAULT 'Ulaanbaatar'::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
DECLARE
  requested record;
  current_variant record;
  lines jsonb := '[]'::jsonb;
  subtotal bigint := 0;
  delivery_fee integer;
  available boolean;
  all_available boolean := true;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF p_city IS DISTINCT FROM 'Ulaanbaatar' THEN RAISE EXCEPTION 'Ulaanbaatar delivery only'; END IF;
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN RAISE EXCEPTION 'Invalid cart'; END IF;
  IF jsonb_array_length(p_items) NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION 'Invalid cart size'; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_items) AS x(value)
    WHERE jsonb_typeof(value) <> 'object' OR value->>'variantId' IS NULL OR value->>'productId' IS NULL
      OR value->>'quantity' IS NULL OR (value->>'quantity') !~ '^[0-9]+$'
      OR (value->>'quantity')::numeric NOT BETWEEN 1 AND 99) THEN RAISE EXCEPTION 'Invalid cart item'; END IF;

  FOR requested IN SELECT (value->>'productId')::uuid AS product_id,
      (value->>'variantId')::uuid AS variant_id, sum((value->>'quantity')::integer)::integer AS quantity
    FROM jsonb_array_elements(p_items) AS x(value) GROUP BY 1,2 ORDER BY 2
  LOOP
    IF requested.quantity NOT BETWEEN 1 AND 99 THEN RAISE EXCEPTION 'Invalid quantity'; END IF;
    SELECT p.name AS product_name, v.name AS variant_name, v.sku, v.price, v.made_to_order, v.lead_time_days,
      i.track_inventory, i.quantity_on_hand, i.quantity_reserved
      INTO current_variant
    FROM public.product_variants v JOIN public.products p ON p.id = v.product_id
    LEFT JOIN public.inventory i ON i.variant_id = v.id
    WHERE v.id = requested.variant_id AND p.id = requested.product_id AND v.active AND p.status = 'published' AND v.price > 0;
    IF NOT FOUND THEN
      all_available := false;
      lines := lines || jsonb_build_array(jsonb_build_object('product_id',requested.product_id,'variant_id',requested.variant_id,'quantity',requested.quantity,'available',false));
      CONTINUE;
    END IF;
    available := coalesce(current_variant.made_to_order OR NOT current_variant.track_inventory
      OR current_variant.quantity_on_hand - current_variant.quantity_reserved >= requested.quantity, false);
    all_available := all_available AND available;
    IF available THEN subtotal := subtotal + current_variant.price::bigint * requested.quantity; END IF;
    lines := lines || jsonb_build_array(jsonb_build_object(
      'product_id',requested.product_id,'variant_id',requested.variant_id,'quantity',requested.quantity,
      'product_name',current_variant.product_name,'variant_name',current_variant.variant_name,'sku',current_variant.sku,
      'unit_price_mnt',current_variant.price,'line_total_mnt',current_variant.price::bigint * requested.quantity,
      'made_to_order',current_variant.made_to_order,'lead_time_days',current_variant.lead_time_days,'available',available));
  END LOOP;
  SELECT delivery_fee_mnt INTO delivery_fee FROM public.shipping_settings WHERE id = true;
  RETURN jsonb_build_object('currency','MNT','city','Ulaanbaatar','items',lines,'items_subtotal_mnt',subtotal,
    'delivery_fee_mnt',delivery_fee,'total_mnt',CASE WHEN all_available AND delivery_fee IS NOT NULL THEN subtotal + delivery_fee ELSE NULL END,
    'all_items_available',all_available,'checkout_enabled',false);
END;
$_$;


--
-- Name: meiro_create_customer_profile(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.meiro_create_customer_profile() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  -- Aucun champ obligatoire supplémentaire ne bloque l'inscription.
  -- Nom et téléphone seront renseignés après connexion.
  INSERT INTO public.profiles (id) VALUES (NEW.id)
    ON CONFLICT (id) DO NOTHING;
  RETURN NEW;
END;
$$;


--
-- Name: meiro_is_admin_account(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.meiro_is_admin_account() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists(select 1 from public.admin_profiles where id = auth.uid() and active = true);
$$;


--
-- Name: meiro_profiles_set_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.meiro_profiles_set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
BEGIN
  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;


--
-- Name: product_is_ready_to_publish(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.product_is_ready_to_publish(p_product_id uuid) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1
    from public.products p
    where p.id = p_product_id
      and p.category_id is not null

      and exists (
        select 1
        from public.product_images pi
        where pi.product_id = p.id
      )

      and exists (
        select 1
        from public.product_variants pv
        where pv.product_id = p.id
          and pv.active = true
      )

      and not exists (
        select 1
        from public.product_variants pv
        where pv.product_id = p.id
          and pv.active = true
          and pv.price <= 0
      )
  );
$$;


--
-- Name: protect_published_product_category(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_published_product_category() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  if old.status = 'published'
     and new.status = 'published'
     and new.category_id is null
  then
    raise exception
      'A published product must have a category';
  end if;

  return new;
end;
$$;


--
-- Name: protect_published_product_last_active_variant(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_published_product_last_active_variant() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  v_status text;
begin
  -- Une variante déjà inactive ne contribue pas
  -- à la condition de publication.
  if old.active is not true then
    return old;
  end if;

  -- Lors d'une modification, ne contrôler que
  -- le passage d'une variante active à inactive.
  if tg_op = 'UPDATE' and new.active is true then
    return new;
  end if;

  -- Verrouiller le produit concerné.
  select status::text
  into v_status
  from public.products
  where id = old.product_id
  for update;

  if v_status = 'published'
     and not exists (
       select 1
       from public.product_variants
       where product_id = old.product_id
         and id <> old.id
         and active = true
     )
  then
    raise exception
      'Cannot remove the last active variant of a published product';
  end if;

  if tg_op = 'UPDATE' then
    return new;
  end if;

  return old;
end;
$$;


--
-- Name: protect_published_product_last_image(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_published_product_last_image() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  v_status text;
begin
  -- Verrouiller le produit pour coordonner les modifications.
  select status::text
  into v_status
  from public.products
  where id = old.product_id
  for update;

  if v_status = 'published'
     and not exists (
       select 1
       from public.product_images
       where product_id = old.product_id
         and id <> old.id
     )
  then
    raise exception
      'Cannot remove the last image of a published product';
  end if;

  return old;
end;
$$;


--
-- Name: protect_published_product_variant_price(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.protect_published_product_variant_price() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  v_status text;
begin
  if new.active is true and new.price <= 0 then
    select status::text
    into v_status
    from public.products
    where id = new.product_id
    for update;

    if v_status = 'published' then
      raise exception
        'An active variant of a published product must have a positive price';
    end if;
  end if;

  return new;
end;
$$;


--
-- Name: set_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  new.updated_at = now();
  return new;
end;
$$;


--
-- Name: validate_product_image_variant(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.validate_product_image_variant() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  -- Une image générale n'a pas de variante : toujours valide
  if new.variant_id is null then
    return new;
  end if;

  -- La variante doit appartenir au même produit que l'image
  if not exists (
    select 1
    from public.product_variants pv
    where pv.id = new.variant_id
      and pv.product_id = new.product_id
  ) then
    raise exception
      'The selected variant does not belong to this product';
  end if;

  return new;
end;
$$;


--
-- Name: validate_product_publication(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.validate_product_publication() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  if new.status = 'published'
     and not public.product_is_ready_to_publish(new.id)
  then
    raise exception
      'Product is not ready to publish: category, image, active variant or price is missing';
  end if;

  return new;
end;
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: admin_profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.admin_profiles (
    id uuid NOT NULL,
    name text NOT NULL,
    role public.admin_role DEFAULT 'admin'::public.admin_role NOT NULL,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT admin_name_not_empty CHECK ((length(TRIM(BOTH FROM name)) > 0))
);


--
-- Name: categories; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.categories (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    slug text NOT NULL,
    description text,
    display_order integer DEFAULT 0 NOT NULL,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT categories_name_not_empty CHECK ((length(TRIM(BOTH FROM name)) > 0)),
    CONSTRAINT categories_slug_not_empty CHECK ((length(TRIM(BOTH FROM slug)) > 0))
);


--
-- Name: collections; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.collections (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    slug text NOT NULL,
    description text,
    featured boolean DEFAULT false NOT NULL,
    display_order integer DEFAULT 0 NOT NULL,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT collections_name_not_empty CHECK ((length(TRIM(BOTH FROM name)) > 0)),
    CONSTRAINT collections_slug_not_empty CHECK ((length(TRIM(BOTH FROM slug)) > 0))
);


--
-- Name: customer_delivery_addresses; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.customer_delivery_addresses (
    user_id uuid NOT NULL,
    recipient_name text NOT NULL,
    phone text NOT NULL,
    city text DEFAULT 'Ulaanbaatar'::text NOT NULL,
    district text NOT NULL,
    khoroo integer NOT NULL,
    address_line text NOT NULL,
    instructions text DEFAULT ''::text NOT NULL,
    address_source text DEFAULT 'other'::text NOT NULL,
    CONSTRAINT customer_delivery_addresses_address_line_check CHECK (((char_length(TRIM(BOTH FROM address_line)) >= 1) AND (char_length(TRIM(BOTH FROM address_line)) <= 1000))),
    CONSTRAINT customer_delivery_addresses_address_source_check CHECK ((address_source = ANY (ARRAY['primary'::text, 'other'::text]))),
    CONSTRAINT customer_delivery_addresses_city_check CHECK ((city = 'Ulaanbaatar'::text)),
    CONSTRAINT customer_delivery_addresses_district_check CHECK ((district = ANY (ARRAY['Баянгол'::text, 'Баянзүрх'::text, 'Сүхбаатар'::text, 'Сонгинохайрхан'::text, 'Хан-Уул'::text, 'Чингэлтэй'::text, 'Налайх'::text, 'Багануур'::text, 'Багахангай'::text]))),
    CONSTRAINT customer_delivery_addresses_instructions_check CHECK ((char_length(instructions) <= 1000)),
    CONSTRAINT customer_delivery_addresses_khoroo_check CHECK (((khoroo >= 1) AND (khoroo <= 100))),
    CONSTRAINT customer_delivery_addresses_phone_check CHECK (((char_length(TRIM(BOTH FROM phone)) >= 1) AND (char_length(TRIM(BOTH FROM phone)) <= 40))),
    CONSTRAINT customer_delivery_addresses_recipient_name_check CHECK (((char_length(TRIM(BOTH FROM recipient_name)) >= 1) AND (char_length(TRIM(BOTH FROM recipient_name)) <= 200)))
);


--
-- Name: customer_primary_addresses; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.customer_primary_addresses (
    user_id uuid NOT NULL,
    city text DEFAULT 'Ulaanbaatar'::text NOT NULL,
    district text NOT NULL,
    khoroo integer NOT NULL,
    address_line text NOT NULL,
    instructions text DEFAULT ''::text NOT NULL,
    CONSTRAINT customer_primary_addresses_address_line_check CHECK (((char_length(TRIM(BOTH FROM address_line)) >= 1) AND (char_length(TRIM(BOTH FROM address_line)) <= 1000))),
    CONSTRAINT customer_primary_addresses_city_check CHECK ((city = 'Ulaanbaatar'::text)),
    CONSTRAINT customer_primary_addresses_district_check CHECK ((district = ANY (ARRAY['Баянгол'::text, 'Баянзүрх'::text, 'Сүхбаатар'::text, 'Сонгинохайрхан'::text, 'Хан-Уул'::text, 'Чингэлтэй'::text, 'Налайх'::text, 'Багануур'::text, 'Багахангай'::text]))),
    CONSTRAINT customer_primary_addresses_instructions_check CHECK ((char_length(instructions) <= 1000)),
    CONSTRAINT customer_primary_addresses_khoroo_check CHECK (((khoroo >= 1) AND (khoroo <= 100)))
);


--
-- Name: homepage_carousel; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.homepage_carousel (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    media_id uuid NOT NULL,
    display_order integer DEFAULT 0 NOT NULL,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    object_position text DEFAULT 'center center'::text NOT NULL,
    product_image_id uuid,
    CONSTRAINT homepage_carousel_object_position_check CHECK ((object_position = ANY (ARRAY['left top'::text, 'center top'::text, 'right top'::text, 'left center'::text, 'center center'::text, 'right center'::text, 'left bottom'::text, 'center bottom'::text, 'right bottom'::text])))
);


--
-- Name: inventory; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.inventory (
    variant_id uuid NOT NULL,
    quantity_on_hand integer DEFAULT 0 NOT NULL,
    quantity_reserved integer DEFAULT 0 NOT NULL,
    low_stock_threshold integer DEFAULT 2 NOT NULL,
    track_inventory boolean DEFAULT true NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT inventory_on_hand_non_negative CHECK ((quantity_on_hand >= 0)),
    CONSTRAINT inventory_quantities_non_negative CHECK (((quantity_on_hand >= 0) AND (quantity_reserved >= 0) AND (low_stock_threshold >= 0))),
    CONSTRAINT inventory_reserved_non_negative CHECK ((quantity_reserved >= 0)),
    CONSTRAINT inventory_reserved_not_above_stock CHECK ((quantity_reserved <= quantity_on_hand)),
    CONSTRAINT inventory_threshold_non_negative CHECK ((low_stock_threshold >= 0))
);


--
-- Name: media; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.media (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    storage_path text NOT NULL,
    filename text NOT NULL,
    alt_text text,
    width integer,
    height integer,
    mime_type text,
    file_size bigint,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT media_file_size_non_negative CHECK (((file_size IS NULL) OR (file_size >= 0))),
    CONSTRAINT media_filename_not_empty CHECK ((length(TRIM(BOTH FROM filename)) > 0)),
    CONSTRAINT media_height_positive CHECK (((height IS NULL) OR (height > 0))),
    CONSTRAINT media_storage_path_not_empty CHECK ((length(TRIM(BOTH FROM storage_path)) > 0)),
    CONSTRAINT media_width_positive CHECK (((width IS NULL) OR (width > 0)))
);


--
-- Name: order_items; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.order_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    order_id uuid NOT NULL,
    product_id uuid,
    variant_id uuid,
    product_name text NOT NULL,
    variant_name text NOT NULL,
    sku text NOT NULL,
    unit_price_mnt integer NOT NULL,
    quantity integer NOT NULL,
    line_total_mnt bigint GENERATED ALWAYS AS (((unit_price_mnt)::bigint * quantity)) STORED,
    made_to_order boolean DEFAULT false NOT NULL,
    lead_time_days integer,
    CONSTRAINT order_items_lead_time_days_check CHECK ((lead_time_days >= 0)),
    CONSTRAINT order_items_quantity_check CHECK (((quantity >= 1) AND (quantity <= 99))),
    CONSTRAINT order_items_unit_price_mnt_check CHECK ((unit_price_mnt >= 0))
);


--
-- Name: orders; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.orders (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid,
    status text DEFAULT 'pending_payment'::text NOT NULL,
    currency text DEFAULT 'MNT'::text NOT NULL,
    items_subtotal_mnt bigint NOT NULL,
    delivery_fee_mnt integer NOT NULL,
    total_mnt bigint GENERATED ALWAYS AS ((items_subtotal_mnt + delivery_fee_mnt)) STORED,
    recipient_name text NOT NULL,
    phone text NOT NULL,
    city text NOT NULL,
    district text NOT NULL,
    khoroo integer NOT NULL,
    address_line text NOT NULL,
    instructions text DEFAULT ''::text NOT NULL,
    tracking_number text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT orders_address_line_check CHECK (((char_length(TRIM(BOTH FROM address_line)) >= 1) AND (char_length(TRIM(BOTH FROM address_line)) <= 1000))),
    CONSTRAINT orders_city_check CHECK ((city = 'Ulaanbaatar'::text)),
    CONSTRAINT orders_currency_check CHECK ((currency = 'MNT'::text)),
    CONSTRAINT orders_delivery_fee_mnt_check CHECK ((delivery_fee_mnt >= 0)),
    CONSTRAINT orders_district_check CHECK ((district = ANY (ARRAY['Баянгол'::text, 'Баянзүрх'::text, 'Сүхбаатар'::text, 'Сонгинохайрхан'::text, 'Хан-Уул'::text, 'Чингэлтэй'::text, 'Налайх'::text, 'Багануур'::text, 'Багахангай'::text]))),
    CONSTRAINT orders_instructions_check CHECK ((char_length(instructions) <= 1000)),
    CONSTRAINT orders_items_subtotal_mnt_check CHECK ((items_subtotal_mnt >= 0)),
    CONSTRAINT orders_khoroo_check CHECK (((khoroo >= 1) AND (khoroo <= 100))),
    CONSTRAINT orders_phone_check CHECK (((char_length(TRIM(BOTH FROM phone)) >= 1) AND (char_length(TRIM(BOTH FROM phone)) <= 40))),
    CONSTRAINT orders_recipient_name_check CHECK (((char_length(TRIM(BOTH FROM recipient_name)) >= 1) AND (char_length(TRIM(BOTH FROM recipient_name)) <= 200))),
    CONSTRAINT orders_status_check CHECK ((status = ANY (ARRAY['pending_payment'::text, 'paid'::text, 'preparing'::text, 'ready_to_ship'::text, 'shipped'::text, 'delivered'::text, 'cancelled'::text, 'expired'::text])))
);


--
-- Name: product_collections; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.product_collections (
    product_id uuid NOT NULL,
    collection_id uuid NOT NULL,
    display_order integer DEFAULT 0 NOT NULL
);


--
-- Name: product_images; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.product_images (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    product_id uuid NOT NULL,
    variant_id uuid,
    media_id uuid NOT NULL,
    is_primary boolean DEFAULT false NOT NULL,
    display_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: product_variants; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.product_variants (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    product_id uuid NOT NULL,
    name text DEFAULT 'Default'::text NOT NULL,
    sku text NOT NULL,
    color text,
    material text,
    price integer NOT NULL,
    active boolean DEFAULT true NOT NULL,
    made_to_order boolean DEFAULT false NOT NULL,
    lead_time_days integer,
    display_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT product_variants_name_sku_required CHECK (((TRIM(BOTH FROM name) <> ''::text) AND (sku IS NOT NULL) AND (TRIM(BOTH FROM sku) <> ''::text))),
    CONSTRAINT product_variants_price_non_negative CHECK ((price >= 0)),
    CONSTRAINT variants_lead_time_non_negative CHECK (((lead_time_days IS NULL) OR (lead_time_days >= 0))),
    CONSTRAINT variants_name_not_empty CHECK ((length(TRIM(BOTH FROM name)) > 0)),
    CONSTRAINT variants_price_non_negative CHECK ((price >= 0)),
    CONSTRAINT variants_sku_not_empty CHECK ((length(TRIM(BOTH FROM sku)) > 0))
);


--
-- Name: products; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.products (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    slug text NOT NULL,
    category_id uuid,
    short_description text,
    description text,
    material text,
    dimensions text,
    status public.product_status DEFAULT 'draft'::public.product_status NOT NULL,
    featured boolean DEFAULT false NOT NULL,
    display_order integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    custom_order_available boolean DEFAULT false NOT NULL,
    custom_order_note text,
    internal_reference text,
    CONSTRAINT products_name_not_empty CHECK ((length(TRIM(BOTH FROM name)) > 0)),
    CONSTRAINT products_slug_not_empty CHECK ((length(TRIM(BOTH FROM slug)) > 0))
);


--
-- Name: profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.profiles (
    id uuid NOT NULL,
    full_name text,
    phone text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT profiles_full_name_length CHECK (((full_name IS NULL) OR ((char_length(full_name) >= 1) AND (char_length(full_name) <= 200)))),
    CONSTRAINT profiles_phone_length CHECK (((phone IS NULL) OR ((char_length(phone) >= 1) AND (char_length(phone) <= 40))))
);


--
-- Name: shipping_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.shipping_settings (
    id boolean DEFAULT true NOT NULL,
    city text DEFAULT 'Ulaanbaatar'::text NOT NULL,
    delivery_fee_mnt integer,
    CONSTRAINT shipping_settings_city_check CHECK ((city = 'Ulaanbaatar'::text)),
    CONSTRAINT shipping_settings_delivery_fee_mnt_check CHECK ((delivery_fee_mnt >= 0)),
    CONSTRAINT shipping_settings_id_check CHECK (id)
);


--
-- Name: stock_movements; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.stock_movements (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    variant_id uuid NOT NULL,
    quantity_change integer NOT NULL,
    movement_type public.stock_movement_type NOT NULL,
    reason text,
    reference text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT stock_movement_not_zero CHECK ((quantity_change <> 0))
);


--
-- Name: variant_availability; Type: VIEW; Schema: public; Owner: -
--

CREATE SCHEMA IF NOT EXISTS meiro_private;
REVOKE ALL ON SCHEMA meiro_private FROM PUBLIC;
GRANT USAGE ON SCHEMA meiro_private TO anon, authenticated, service_role;
CREATE FUNCTION meiro_private.variant_availability(p_variant_id uuid) RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO '' AS $function$ select case when v.made_to_order then 'made_to_order' when not i.track_inventory then 'available' when i.quantity_on_hand - i.quantity_reserved <= 0 then 'sold_out' when i.quantity_on_hand - i.quantity_reserved <= i.low_stock_threshold then 'low_stock' else 'available' end from public.product_variants v join public.products p on p.id = v.product_id join public.inventory i on i.variant_id = v.id where v.id = p_variant_id and ((v.active and p.status = 'published') or public.is_meiro_admin()) $function$;
REVOKE ALL ON FUNCTION meiro_private.variant_availability(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION meiro_private.variant_availability(uuid) TO anon, authenticated, service_role;
CREATE VIEW public.variant_availability WITH (security_invoker='true') AS
 SELECT id AS variant_id,
    meiro_private.variant_availability(id) AS availability
   FROM public.product_variants v
  WHERE (meiro_private.variant_availability(id) IS NOT NULL);


--
-- Name: admin_profiles admin_profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.admin_profiles
    ADD CONSTRAINT admin_profiles_pkey PRIMARY KEY (id);


--
-- Name: categories categories_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.categories
    ADD CONSTRAINT categories_pkey PRIMARY KEY (id);


--
-- Name: categories categories_slug_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.categories
    ADD CONSTRAINT categories_slug_key UNIQUE (slug);


--
-- Name: collections collections_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.collections
    ADD CONSTRAINT collections_pkey PRIMARY KEY (id);


--
-- Name: collections collections_slug_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.collections
    ADD CONSTRAINT collections_slug_key UNIQUE (slug);


--
-- Name: customer_delivery_addresses customer_delivery_addresses_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.customer_delivery_addresses
    ADD CONSTRAINT customer_delivery_addresses_pkey PRIMARY KEY (user_id);


--
-- Name: customer_primary_addresses customer_primary_addresses_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.customer_primary_addresses
    ADD CONSTRAINT customer_primary_addresses_pkey PRIMARY KEY (user_id);


--
-- Name: homepage_carousel homepage_carousel_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.homepage_carousel
    ADD CONSTRAINT homepage_carousel_pkey PRIMARY KEY (id);


--
-- Name: inventory inventory_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.inventory
    ADD CONSTRAINT inventory_pkey PRIMARY KEY (variant_id);


--
-- Name: media media_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.media
    ADD CONSTRAINT media_pkey PRIMARY KEY (id);


--
-- Name: media media_storage_path_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.media
    ADD CONSTRAINT media_storage_path_key UNIQUE (storage_path);


--
-- Name: order_items order_items_order_id_variant_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_order_id_variant_id_key UNIQUE (order_id, variant_id);


--
-- Name: order_items order_items_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_pkey PRIMARY KEY (id);


--
-- Name: orders orders_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_pkey PRIMARY KEY (id);


--
-- Name: product_collections product_collections_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_collections
    ADD CONSTRAINT product_collections_pkey PRIMARY KEY (product_id, collection_id);


--
-- Name: product_images product_images_id_media_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_images
    ADD CONSTRAINT product_images_id_media_id_key UNIQUE (id, media_id);


--
-- Name: product_images product_images_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_images
    ADD CONSTRAINT product_images_pkey PRIMARY KEY (id);


--
-- Name: product_images product_images_product_id_variant_id_media_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_images
    ADD CONSTRAINT product_images_product_id_variant_id_media_id_key UNIQUE (product_id, variant_id, media_id);


--
-- Name: product_variants product_variants_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_variants
    ADD CONSTRAINT product_variants_pkey PRIMARY KEY (id);


--
-- Name: product_variants product_variants_sku_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_variants
    ADD CONSTRAINT product_variants_sku_key UNIQUE (sku);


--
-- Name: products products_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_pkey PRIMARY KEY (id);


--
-- Name: products products_slug_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_slug_key UNIQUE (slug);


--
-- Name: profiles profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_pkey PRIMARY KEY (id);


--
-- Name: shipping_settings shipping_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.shipping_settings
    ADD CONSTRAINT shipping_settings_pkey PRIMARY KEY (id);


--
-- Name: stock_movements stock_movements_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_pkey PRIMARY KEY (id);


--
-- Name: homepage_carousel_legacy_media_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX homepage_carousel_legacy_media_unique ON public.homepage_carousel USING btree (media_id) WHERE (product_image_id IS NULL);


--
-- Name: homepage_carousel_media_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX homepage_carousel_media_id_idx ON public.homepage_carousel USING btree (media_id);


--
-- Name: homepage_carousel_product_photo_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX homepage_carousel_product_photo_unique ON public.homepage_carousel USING btree (product_image_id);


--
-- Name: idx_product_collections_collection; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_product_collections_collection ON public.product_collections USING btree (collection_id);


--
-- Name: idx_product_images_media; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_product_images_media ON public.product_images USING btree (media_id);


--
-- Name: idx_product_images_product; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_product_images_product ON public.product_images USING btree (product_id);


--
-- Name: idx_product_images_variant; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_product_images_variant ON public.product_images USING btree (variant_id);


--
-- Name: idx_products_category; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_products_category ON public.products USING btree (category_id);


--
-- Name: idx_products_display_order; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_products_display_order ON public.products USING btree (display_order);


--
-- Name: idx_products_featured; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_products_featured ON public.products USING btree (featured) WHERE (featured = true);


--
-- Name: idx_products_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_products_status ON public.products USING btree (status);


--
-- Name: idx_stock_movements_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_stock_movements_created_at ON public.stock_movements USING btree (created_at DESC);


--
-- Name: idx_stock_movements_variant; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_stock_movements_variant ON public.stock_movements USING btree (variant_id);


--
-- Name: idx_variants_active; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_variants_active ON public.product_variants USING btree (active);


--
-- Name: idx_variants_product; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_variants_product ON public.product_variants USING btree (product_id);


--
-- Name: inventory_variant_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX inventory_variant_unique ON public.inventory USING btree (variant_id);


--
-- Name: order_items_order_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX order_items_order_idx ON public.order_items USING btree (order_id);


--
-- Name: orders_customer_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX orders_customer_date_idx ON public.orders USING btree (user_id, created_at DESC);


--
-- Name: product_images_one_primary_per_product; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX product_images_one_primary_per_product ON public.product_images USING btree (product_id) WHERE (is_primary = true);


--
-- Name: product_images_unique_product_media; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX product_images_unique_product_media ON public.product_images USING btree (product_id, media_id) WHERE (variant_id IS NULL);


--
-- Name: product_images_unique_variant_media; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX product_images_unique_variant_media ON public.product_images USING btree (variant_id, media_id) WHERE (variant_id IS NOT NULL);


--
-- Name: product_variants_sku_unique_ci; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX product_variants_sku_unique_ci ON public.product_variants USING btree (upper(sku)) WHERE ((sku IS NOT NULL) AND (TRIM(BOTH FROM sku) <> ''::text));


--
-- Name: products_internal_reference_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX products_internal_reference_unique ON public.products USING btree (upper(internal_reference)) WHERE ((internal_reference IS NOT NULL) AND (internal_reference <> ''::text));


--
-- Name: categories categories_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER categories_set_updated_at BEFORE UPDATE ON public.categories FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: collections collections_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER collections_set_updated_at BEFORE UPDATE ON public.collections FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: inventory inventory_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER inventory_set_updated_at BEFORE UPDATE ON public.inventory FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: profiles meiro_profiles_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER meiro_profiles_updated_at BEFORE UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.meiro_profiles_set_updated_at();


--
-- Name: products products_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER products_set_updated_at BEFORE UPDATE ON public.products FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: product_variants protect_published_last_variant_deactivate; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER protect_published_last_variant_deactivate BEFORE UPDATE OF active ON public.product_variants FOR EACH ROW WHEN (((old.active IS TRUE) AND (new.active IS FALSE))) EXECUTE FUNCTION public.protect_published_product_last_active_variant();


--
-- Name: product_variants protect_published_last_variant_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER protect_published_last_variant_delete BEFORE DELETE ON public.product_variants FOR EACH ROW EXECUTE FUNCTION public.protect_published_product_last_active_variant();


--
-- Name: products protect_published_product_category; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER protect_published_product_category BEFORE UPDATE OF category_id, status ON public.products FOR EACH ROW EXECUTE FUNCTION public.protect_published_product_category();


--
-- Name: product_images protect_published_product_last_image_delete; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER protect_published_product_last_image_delete BEFORE DELETE ON public.product_images FOR EACH ROW EXECUTE FUNCTION public.protect_published_product_last_image();


--
-- Name: product_variants protect_published_variant_price; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER protect_published_variant_price BEFORE INSERT OR UPDATE OF price, active ON public.product_variants FOR EACH ROW EXECUTE FUNCTION public.protect_published_product_variant_price();


--
-- Name: product_images validate_product_image_variant_trigger; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER validate_product_image_variant_trigger BEFORE INSERT OR UPDATE OF product_id, variant_id ON public.product_images FOR EACH ROW EXECUTE FUNCTION public.validate_product_image_variant();


--
-- Name: products validate_product_publication_status; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER validate_product_publication_status BEFORE UPDATE OF status ON public.products FOR EACH ROW WHEN (((new.status = 'published'::public.product_status) AND (old.status IS DISTINCT FROM new.status))) EXECUTE FUNCTION public.validate_product_publication();


--
-- Name: product_variants variant_create_inventory; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER variant_create_inventory AFTER INSERT ON public.product_variants FOR EACH ROW EXECUTE FUNCTION public.create_variant_inventory();


--
-- Name: product_variants variants_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER variants_set_updated_at BEFORE UPDATE ON public.product_variants FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: admin_profiles admin_profiles_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.admin_profiles
    ADD CONSTRAINT admin_profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: customer_delivery_addresses customer_delivery_addresses_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.customer_delivery_addresses
    ADD CONSTRAINT customer_delivery_addresses_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: customer_primary_addresses customer_primary_addresses_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.customer_primary_addresses
    ADD CONSTRAINT customer_primary_addresses_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: homepage_carousel homepage_carousel_media_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.homepage_carousel
    ADD CONSTRAINT homepage_carousel_media_id_fkey FOREIGN KEY (media_id) REFERENCES public.media(id) ON DELETE RESTRICT;


--
-- Name: homepage_carousel homepage_carousel_product_image_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.homepage_carousel
    ADD CONSTRAINT homepage_carousel_product_image_fkey FOREIGN KEY (product_image_id, media_id) REFERENCES public.product_images(id, media_id) ON DELETE CASCADE;


--
-- Name: inventory inventory_variant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.inventory
    ADD CONSTRAINT inventory_variant_id_fkey FOREIGN KEY (variant_id) REFERENCES public.product_variants(id) ON DELETE CASCADE;


--
-- Name: order_items order_items_order_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_order_id_fkey FOREIGN KEY (order_id) REFERENCES public.orders(id) ON DELETE CASCADE;


--
-- Name: order_items order_items_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE SET NULL;


--
-- Name: order_items order_items_variant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.order_items
    ADD CONSTRAINT order_items_variant_id_fkey FOREIGN KEY (variant_id) REFERENCES public.product_variants(id) ON DELETE SET NULL;


--
-- Name: orders orders_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.orders
    ADD CONSTRAINT orders_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: product_collections product_collections_collection_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_collections
    ADD CONSTRAINT product_collections_collection_id_fkey FOREIGN KEY (collection_id) REFERENCES public.collections(id) ON DELETE CASCADE;


--
-- Name: product_collections product_collections_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_collections
    ADD CONSTRAINT product_collections_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE CASCADE;


--
-- Name: product_images product_images_media_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_images
    ADD CONSTRAINT product_images_media_id_fkey FOREIGN KEY (media_id) REFERENCES public.media(id) ON DELETE RESTRICT;


--
-- Name: product_images product_images_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_images
    ADD CONSTRAINT product_images_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE CASCADE;


--
-- Name: product_images product_images_variant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_images
    ADD CONSTRAINT product_images_variant_id_fkey FOREIGN KEY (variant_id) REFERENCES public.product_variants(id) ON DELETE CASCADE;


--
-- Name: product_variants product_variants_product_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.product_variants
    ADD CONSTRAINT product_variants_product_id_fkey FOREIGN KEY (product_id) REFERENCES public.products(id) ON DELETE CASCADE;


--
-- Name: products products_category_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_category_id_fkey FOREIGN KEY (category_id) REFERENCES public.categories(id) ON DELETE RESTRICT;


--
-- Name: profiles profiles_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: stock_movements stock_movements_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.admin_profiles(id) ON DELETE SET NULL;


--
-- Name: stock_movements stock_movements_variant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_variant_id_fkey FOREIGN KEY (variant_id) REFERENCES public.product_variants(id) ON DELETE CASCADE;


--
-- Name: homepage_carousel Admins can delete homepage carousel; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can delete homepage carousel" ON public.homepage_carousel FOR DELETE USING (public.is_meiro_admin());


--
-- Name: homepage_carousel Admins can insert homepage carousel; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can insert homepage carousel" ON public.homepage_carousel FOR INSERT WITH CHECK (public.is_meiro_admin());


--
-- Name: admin_profiles Admins can read admin profiles; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can read admin profiles" ON public.admin_profiles FOR SELECT TO authenticated USING (public.is_meiro_admin());


--
-- Name: homepage_carousel Admins can update homepage carousel; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins can update homepage carousel" ON public.homepage_carousel FOR UPDATE USING (public.is_meiro_admin()) WITH CHECK (public.is_meiro_admin());


--
-- Name: categories Admins manage categories; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage categories" ON public.categories TO authenticated USING (public.is_meiro_admin()) WITH CHECK (public.is_meiro_admin());


--
-- Name: collections Admins manage collections; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage collections" ON public.collections TO authenticated USING (public.is_meiro_admin()) WITH CHECK (public.is_meiro_admin());


--
-- Name: inventory Admins manage inventory; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage inventory" ON public.inventory TO authenticated USING (public.is_meiro_admin()) WITH CHECK (public.is_meiro_admin());


--
-- Name: media Admins manage media; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage media" ON public.media TO authenticated USING (public.is_meiro_admin()) WITH CHECK (public.is_meiro_admin());


--
-- Name: product_collections Admins manage product collections; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage product collections" ON public.product_collections TO authenticated USING (public.is_meiro_admin()) WITH CHECK (public.is_meiro_admin());


--
-- Name: product_images Admins manage product images; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage product images" ON public.product_images TO authenticated USING (public.is_meiro_admin()) WITH CHECK (public.is_meiro_admin());


--
-- Name: products Admins manage products; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage products" ON public.products TO authenticated USING (public.is_meiro_admin()) WITH CHECK (public.is_meiro_admin());


--
-- Name: stock_movements Admins manage stock movements; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage stock movements" ON public.stock_movements TO authenticated USING (public.is_meiro_admin()) WITH CHECK (public.is_meiro_admin());


--
-- Name: product_variants Admins manage variants; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Admins manage variants" ON public.product_variants TO authenticated USING (public.is_meiro_admin()) WITH CHECK (public.is_meiro_admin());


--
-- Name: categories Public can read active categories; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Public can read active categories" ON public.categories FOR SELECT TO authenticated, anon USING ((active = true));


--
-- Name: collections Public can read active collections; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Public can read active collections" ON public.collections FOR SELECT TO authenticated, anon USING ((active = true));


--
-- Name: homepage_carousel Public can read active homepage carousel; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Public can read active homepage carousel" ON public.homepage_carousel FOR SELECT USING (((active = true) OR public.is_meiro_admin()));


--
-- Name: product_variants Public can read active published variants; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Public can read active published variants" ON public.product_variants FOR SELECT TO authenticated, anon USING (((active = true) AND (EXISTS ( SELECT 1
   FROM public.products p
  WHERE ((p.id = product_variants.product_id) AND (p.status = 'published'::public.product_status))))));


--
-- Name: media Public can read displayed media; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Public can read displayed media" ON public.media FOR SELECT TO authenticated, anon USING (((EXISTS ( SELECT 1
   FROM (public.product_images pi
     JOIN public.products p ON ((p.id = pi.product_id)))
  WHERE ((pi.media_id = media.id) AND (p.status = 'published'::public.product_status)))) OR (EXISTS ( SELECT 1
   FROM public.homepage_carousel h
  WHERE ((h.media_id = media.id) AND h.active)))));


--
-- Name: product_collections Public can read published product collections; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Public can read published product collections" ON public.product_collections FOR SELECT TO authenticated, anon USING ((EXISTS ( SELECT 1
   FROM public.products p
  WHERE ((p.id = product_collections.product_id) AND (p.status = 'published'::public.product_status)))));


--
-- Name: product_images Public can read published product images; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Public can read published product images" ON public.product_images FOR SELECT TO authenticated, anon USING ((EXISTS ( SELECT 1
   FROM public.products p
  WHERE ((p.id = product_images.product_id) AND (p.status = 'published'::public.product_status)))));


--
-- Name: products Public can read published products; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Public can read published products" ON public.products FOR SELECT TO authenticated, anon USING ((status = 'published'::public.product_status));


--
-- Name: admin_profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.admin_profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: categories; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.categories ENABLE ROW LEVEL SECURITY;

--
-- Name: collections; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.collections ENABLE ROW LEVEL SECURITY;

--
-- Name: customer_delivery_addresses; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.customer_delivery_addresses ENABLE ROW LEVEL SECURITY;

--
-- Name: customer_primary_addresses; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.customer_primary_addresses ENABLE ROW LEVEL SECURITY;

--
-- Name: customer_delivery_addresses delivery_address_insert_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY delivery_address_insert_own ON public.customer_delivery_addresses FOR INSERT TO authenticated WITH CHECK ((user_id = ( SELECT auth.uid() AS uid)));


--
-- Name: customer_delivery_addresses delivery_address_select_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY delivery_address_select_own ON public.customer_delivery_addresses FOR SELECT TO authenticated USING ((user_id = ( SELECT auth.uid() AS uid)));


--
-- Name: customer_delivery_addresses delivery_address_update_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY delivery_address_update_own ON public.customer_delivery_addresses FOR UPDATE TO authenticated USING ((user_id = ( SELECT auth.uid() AS uid))) WITH CHECK ((user_id = ( SELECT auth.uid() AS uid)));


--
-- Name: homepage_carousel; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.homepage_carousel ENABLE ROW LEVEL SECURITY;

--
-- Name: inventory; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.inventory ENABLE ROW LEVEL SECURITY;

--
-- Name: media; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.media ENABLE ROW LEVEL SECURITY;

--
-- Name: order_items; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.order_items ENABLE ROW LEVEL SECURITY;

--
-- Name: order_items order_items_read_own_or_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY order_items_read_own_or_admin ON public.order_items FOR SELECT TO authenticated USING ((EXISTS ( SELECT 1
   FROM public.orders o
  WHERE ((o.id = order_items.order_id) AND ((o.user_id = ( SELECT auth.uid() AS uid)) OR public.is_meiro_admin())))));


--
-- Name: orders; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;

--
-- Name: orders orders_read_own_or_admin; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY orders_read_own_or_admin ON public.orders FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR public.is_meiro_admin()));


--
-- Name: customer_primary_addresses primary_address_insert_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY primary_address_insert_own ON public.customer_primary_addresses FOR INSERT TO authenticated WITH CHECK ((user_id = ( SELECT auth.uid() AS uid)));


--
-- Name: customer_primary_addresses primary_address_select_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY primary_address_select_own ON public.customer_primary_addresses FOR SELECT TO authenticated USING ((user_id = ( SELECT auth.uid() AS uid)));


--
-- Name: customer_primary_addresses primary_address_update_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY primary_address_update_own ON public.customer_primary_addresses FOR UPDATE TO authenticated USING ((user_id = ( SELECT auth.uid() AS uid))) WITH CHECK ((user_id = ( SELECT auth.uid() AS uid)));


--
-- Name: product_collections; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.product_collections ENABLE ROW LEVEL SECURITY;

--
-- Name: product_images; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.product_images ENABLE ROW LEVEL SECURITY;

--
-- Name: product_variants; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.product_variants ENABLE ROW LEVEL SECURITY;

--
-- Name: products; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;

--
-- Name: profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: profiles profiles_select_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY profiles_select_own ON public.profiles FOR SELECT TO authenticated USING ((id = ( SELECT auth.uid() AS uid)));


--
-- Name: profiles profiles_update_own; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY profiles_update_own ON public.profiles FOR UPDATE TO authenticated USING ((id = ( SELECT auth.uid() AS uid))) WITH CHECK ((id = ( SELECT auth.uid() AS uid)));


--
-- Name: shipping_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.shipping_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: stock_movements; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.stock_movements ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO postgres;
GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION admin_adjust_inventory(p_variant_id uuid, p_quantity_on_hand integer, p_low_stock_threshold integer, p_track_inventory boolean); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_adjust_inventory(p_variant_id uuid, p_quantity_on_hand integer, p_low_stock_threshold integer, p_track_inventory boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_adjust_inventory(p_variant_id uuid, p_quantity_on_hand integer, p_low_stock_threshold integer, p_track_inventory boolean) TO authenticated;
GRANT ALL ON FUNCTION public.admin_adjust_inventory(p_variant_id uuid, p_quantity_on_hand integer, p_low_stock_threshold integer, p_track_inventory boolean) TO service_role;


--
-- Name: FUNCTION admin_change_product_internal_reference(p_product_id uuid, p_new_reference text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_change_product_internal_reference(p_product_id uuid, p_new_reference text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_change_product_internal_reference(p_product_id uuid, p_new_reference text) TO authenticated;
GRANT ALL ON FUNCTION public.admin_change_product_internal_reference(p_product_id uuid, p_new_reference text) TO service_role;


--
-- Name: FUNCTION admin_delete_product(p_product_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_delete_product(p_product_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_delete_product(p_product_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.admin_delete_product(p_product_id uuid) TO service_role;


--
-- Name: FUNCTION admin_delete_product_variant(p_variant_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_delete_product_variant(p_variant_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_delete_product_variant(p_variant_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.admin_delete_product_variant(p_variant_id uuid) TO service_role;


--
-- Name: FUNCTION admin_remove_product_image(p_image_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_remove_product_image(p_image_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_remove_product_image(p_image_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.admin_remove_product_image(p_image_id uuid) TO service_role;


--
-- Name: FUNCTION admin_save_product(p_product_id uuid, p_product jsonb, p_variants jsonb); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_save_product(p_product_id uuid, p_product jsonb, p_variants jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_save_product(p_product_id uuid, p_product jsonb, p_variants jsonb) TO authenticated;
GRANT ALL ON FUNCTION public.admin_save_product(p_product_id uuid, p_product jsonb, p_variants jsonb) TO service_role;


--
-- Name: FUNCTION admin_set_primary_product_image(p_image_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.admin_set_primary_product_image(p_image_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.admin_set_primary_product_image(p_image_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.admin_set_primary_product_image(p_image_id uuid) TO service_role;


--
-- Name: FUNCTION create_variant_inventory(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.create_variant_inventory() FROM PUBLIC;
GRANT ALL ON FUNCTION public.create_variant_inventory() TO service_role;


--
-- Name: FUNCTION is_meiro_admin(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.is_meiro_admin() TO anon;
GRANT ALL ON FUNCTION public.is_meiro_admin() TO authenticated;
GRANT ALL ON FUNCTION public.is_meiro_admin() TO service_role;


--
-- Name: FUNCTION meiro_checkout_preview(p_items jsonb, p_city text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.meiro_checkout_preview(p_items jsonb, p_city text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.meiro_checkout_preview(p_items jsonb, p_city text) TO authenticated;
GRANT ALL ON FUNCTION public.meiro_checkout_preview(p_items jsonb, p_city text) TO service_role;


--
-- Name: FUNCTION meiro_create_customer_profile(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.meiro_create_customer_profile() FROM PUBLIC;
GRANT ALL ON FUNCTION public.meiro_create_customer_profile() TO service_role;


--
-- Name: FUNCTION meiro_is_admin_account(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.meiro_is_admin_account() FROM PUBLIC;
GRANT ALL ON FUNCTION public.meiro_is_admin_account() TO authenticated;
GRANT ALL ON FUNCTION public.meiro_is_admin_account() TO service_role;


--
-- Name: FUNCTION meiro_profiles_set_updated_at(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.meiro_profiles_set_updated_at() FROM PUBLIC;
GRANT ALL ON FUNCTION public.meiro_profiles_set_updated_at() TO service_role;


--
-- Name: FUNCTION product_is_ready_to_publish(p_product_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.product_is_ready_to_publish(p_product_id uuid) TO anon;
GRANT ALL ON FUNCTION public.product_is_ready_to_publish(p_product_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.product_is_ready_to_publish(p_product_id uuid) TO service_role;


--
-- Name: FUNCTION protect_published_product_category(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.protect_published_product_category() TO anon;
GRANT ALL ON FUNCTION public.protect_published_product_category() TO authenticated;
GRANT ALL ON FUNCTION public.protect_published_product_category() TO service_role;


--
-- Name: FUNCTION protect_published_product_last_active_variant(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.protect_published_product_last_active_variant() TO anon;
GRANT ALL ON FUNCTION public.protect_published_product_last_active_variant() TO authenticated;
GRANT ALL ON FUNCTION public.protect_published_product_last_active_variant() TO service_role;


--
-- Name: FUNCTION protect_published_product_last_image(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.protect_published_product_last_image() TO anon;
GRANT ALL ON FUNCTION public.protect_published_product_last_image() TO authenticated;
GRANT ALL ON FUNCTION public.protect_published_product_last_image() TO service_role;


--
-- Name: FUNCTION protect_published_product_variant_price(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.protect_published_product_variant_price() TO anon;
GRANT ALL ON FUNCTION public.protect_published_product_variant_price() TO authenticated;
GRANT ALL ON FUNCTION public.protect_published_product_variant_price() TO service_role;


--
-- Name: FUNCTION set_updated_at(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_updated_at() TO anon;
GRANT ALL ON FUNCTION public.set_updated_at() TO authenticated;
GRANT ALL ON FUNCTION public.set_updated_at() TO service_role;


--
-- Name: FUNCTION validate_product_image_variant(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.validate_product_image_variant() TO anon;
GRANT ALL ON FUNCTION public.validate_product_image_variant() TO authenticated;
GRANT ALL ON FUNCTION public.validate_product_image_variant() TO service_role;


--
-- Name: FUNCTION validate_product_publication(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.validate_product_publication() TO anon;
GRANT ALL ON FUNCTION public.validate_product_publication() TO authenticated;
GRANT ALL ON FUNCTION public.validate_product_publication() TO service_role;


--
-- Name: TABLE admin_profiles; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.admin_profiles TO anon;
GRANT ALL ON TABLE public.admin_profiles TO authenticated;
GRANT ALL ON TABLE public.admin_profiles TO service_role;


--
-- Name: TABLE categories; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.categories TO anon;
GRANT ALL ON TABLE public.categories TO authenticated;
GRANT ALL ON TABLE public.categories TO service_role;


--
-- Name: TABLE collections; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.collections TO anon;
GRANT ALL ON TABLE public.collections TO authenticated;
GRANT ALL ON TABLE public.collections TO service_role;


--
-- Name: TABLE customer_delivery_addresses; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.customer_delivery_addresses TO service_role;
GRANT SELECT,INSERT ON TABLE public.customer_delivery_addresses TO authenticated;


--
-- Name: COLUMN customer_delivery_addresses.recipient_name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(recipient_name) ON TABLE public.customer_delivery_addresses TO authenticated;


--
-- Name: COLUMN customer_delivery_addresses.phone; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(phone) ON TABLE public.customer_delivery_addresses TO authenticated;


--
-- Name: COLUMN customer_delivery_addresses.city; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(city) ON TABLE public.customer_delivery_addresses TO authenticated;


--
-- Name: COLUMN customer_delivery_addresses.district; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(district) ON TABLE public.customer_delivery_addresses TO authenticated;


--
-- Name: COLUMN customer_delivery_addresses.khoroo; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(khoroo) ON TABLE public.customer_delivery_addresses TO authenticated;


--
-- Name: COLUMN customer_delivery_addresses.address_line; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(address_line) ON TABLE public.customer_delivery_addresses TO authenticated;


--
-- Name: COLUMN customer_delivery_addresses.instructions; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(instructions) ON TABLE public.customer_delivery_addresses TO authenticated;


--
-- Name: COLUMN customer_delivery_addresses.address_source; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(address_source) ON TABLE public.customer_delivery_addresses TO authenticated;


--
-- Name: TABLE customer_primary_addresses; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.customer_primary_addresses TO service_role;
GRANT SELECT,INSERT ON TABLE public.customer_primary_addresses TO authenticated;


--
-- Name: COLUMN customer_primary_addresses.city; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(city) ON TABLE public.customer_primary_addresses TO authenticated;


--
-- Name: COLUMN customer_primary_addresses.district; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(district) ON TABLE public.customer_primary_addresses TO authenticated;


--
-- Name: COLUMN customer_primary_addresses.khoroo; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(khoroo) ON TABLE public.customer_primary_addresses TO authenticated;


--
-- Name: COLUMN customer_primary_addresses.address_line; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(address_line) ON TABLE public.customer_primary_addresses TO authenticated;


--
-- Name: COLUMN customer_primary_addresses.instructions; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(instructions) ON TABLE public.customer_primary_addresses TO authenticated;


--
-- Name: TABLE homepage_carousel; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.homepage_carousel TO anon;
GRANT ALL ON TABLE public.homepage_carousel TO authenticated;
GRANT ALL ON TABLE public.homepage_carousel TO service_role;


--
-- Name: TABLE inventory; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,MAINTAIN ON TABLE public.inventory TO anon;
GRANT ALL ON TABLE public.inventory TO authenticated;
GRANT ALL ON TABLE public.inventory TO service_role;


--
-- Name: TABLE media; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.media TO anon;
GRANT ALL ON TABLE public.media TO authenticated;
GRANT ALL ON TABLE public.media TO service_role;


--
-- Name: TABLE order_items; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.order_items TO service_role;
GRANT SELECT ON TABLE public.order_items TO authenticated;


--
-- Name: TABLE orders; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.orders TO service_role;
GRANT SELECT ON TABLE public.orders TO authenticated;


--
-- Name: TABLE product_collections; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.product_collections TO anon;
GRANT ALL ON TABLE public.product_collections TO authenticated;
GRANT ALL ON TABLE public.product_collections TO service_role;


--
-- Name: TABLE product_images; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.product_images TO anon;
GRANT ALL ON TABLE public.product_images TO authenticated;
GRANT ALL ON TABLE public.product_images TO service_role;


--
-- Name: TABLE product_variants; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,MAINTAIN ON TABLE public.product_variants TO anon;
GRANT ALL ON TABLE public.product_variants TO authenticated;
GRANT ALL ON TABLE public.product_variants TO service_role;


--
-- Name: TABLE products; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,MAINTAIN ON TABLE public.products TO anon;
GRANT ALL ON TABLE public.products TO authenticated;
GRANT ALL ON TABLE public.products TO service_role;


--
-- Name: TABLE profiles; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.profiles TO service_role;
GRANT SELECT ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.full_name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(full_name) ON TABLE public.profiles TO authenticated;


--
-- Name: COLUMN profiles.phone; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(phone) ON TABLE public.profiles TO authenticated;


--
-- Name: TABLE shipping_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.shipping_settings TO service_role;


--
-- Name: TABLE stock_movements; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,MAINTAIN ON TABLE public.stock_movements TO anon;
GRANT ALL ON TABLE public.stock_movements TO authenticated;
GRANT ALL ON TABLE public.stock_movements TO service_role;


--
-- Name: TABLE variant_availability; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.variant_availability TO anon;
GRANT ALL ON TABLE public.variant_availability TO authenticated;
GRANT ALL ON TABLE public.variant_availability TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--







--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--







--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--







--
-- PostgreSQL database dump complete
--


