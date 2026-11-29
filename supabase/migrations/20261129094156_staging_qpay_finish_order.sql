CREATE OR REPLACE FUNCTION public.meiro_finish_qpay_order(p_order uuid, p_invoice text, p_action text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE o public.orders%ROWTYPE; l record; target text; p public.qpay_payments%ROWTYPE;
BEGIN

IF p_action NOT IN ('paid','cancelled') OR p_action IS NULL THEN RAISE EXCEPTION 'Invalid action'; END IF;
SELECT * INTO o FROM public.orders WHERE id=p_order AND payment_provider='qpay' FOR UPDATE;
IF NOT FOUND THEN RAISE EXCEPTION 'Order not found'; END IF;
SELECT * INTO p FROM public.qpay_payments WHERE order_id=o.id AND invoice_id=p_invoice FOR UPDATE; IF NOT FOUND OR p.amount_mnt<>o.total_mnt THEN RAISE EXCEPTION 'Invoice mismatch'; END IF; IF o.status<>'pending_payment' THEN RETURN o.status; END IF;
target:=p_action;

FOR l IN SELECT variant_id,sum(reserved_quantity)::integer qty FROM public.order_items WHERE order_id=o.id AND reserved_quantity>0 GROUP BY variant_id ORDER BY variant_id LOOP
UPDATE public.inventory SET quantity_reserved=quantity_reserved-l.qty,quantity_on_hand=quantity_on_hand-CASE WHEN target='paid' THEN l.qty ELSE 0 END WHERE variant_id=l.variant_id AND quantity_reserved>=l.qty;
IF NOT FOUND THEN RAISE EXCEPTION 'Reservation missing'; END IF;
INSERT INTO public.stock_movements(variant_id,quantity_change,movement_type,reference) VALUES(l.variant_id,-l.qty,CASE WHEN target='paid' THEN 'sale'::public.stock_movement_type ELSE 'release'::public.stock_movement_type END,o.id::text);
END LOOP;
UPDATE public.orders SET status=target,paid_at=CASE WHEN target='paid' THEN now() ELSE NULL END WHERE id=o.id;
UPDATE public.qpay_payments SET status=target, verified_at=now(), updated_at=now() WHERE order_id=o.id; RETURN target; END $function$
;
REVOKE ALL ON FUNCTION public.meiro_finish_qpay_order(uuid,text,text) FROM PUBLIC,anon,authenticated; GRANT EXECUTE ON FUNCTION public.meiro_finish_qpay_order(uuid,text,text) TO service_role;