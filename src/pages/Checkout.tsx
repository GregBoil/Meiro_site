import { useCallback, useEffect, useRef, useState, type FormEvent } from "react";
import { Link, useSearchParams, useNavigate } from "react-router-dom";
import { useAuth } from "../auth/AuthProvider";
import type { CartItem } from "../commerce/types";
import { useCart } from "../commerce/CartProvider";
import RequireUser from "../components/RequireUser";
import { supabase } from "../services/supabase";
import { formatPrice } from "../data/products";
import {
  checkoutPreview,
  orderStatuses,
  deliveryDistricts,
  loadDeliveryAddress,
  saveDeliveryAddress,
  type CheckoutPreview,
  type DeliveryAddress,
  type AddressSource,
} from "../services/orders";

import "./QpayCheckout.css";

function safeBankLogo(value?: string): string | undefined {
  if (!value || value.length > 2048) return;
  try {
    const url = new URL(value);
    if (url.protocol === "https:" && !url.username && !url.password && ["https://qpay.mn", "https://s3.qpay.mn"].includes(url.origin)) return url.href;
  } catch { /* Keep the bank name as fallback. */ }
}

function BankLogo({logo}: {logo?: string}) {
  const [failed, setFailed] = useState(false);
  const src = safeBankLogo(logo);
  return src && !failed ? <img className="qpay-bank-logo" src={src} alt="" referrerPolicy="no-referrer" onError={()=>setFailed(true)} /> : null;
}

export default function Checkout() {
  const { session } = useAuth();
  const [params] = useSearchParams();
  const requestedOrder = params.get("order");
  const newCheckout = params.get("new") === "1" && !requestedOrder;
  return (
    <RequireUser>
      {session && (
        <CheckoutForm key={session.user.id + ":" + (requestedOrder ?? "") + ":" + newCheckout} userId={session.user.id} requestedOrder={requestedOrder} newCheckout={newCheckout} />
      )}
    </RequireUser>
  );
}

function CheckoutForm({ userId, requestedOrder, newCheckout }: { userId: string; requestedOrder: string | null; newCheckout: boolean }) {
  const navigate = useNavigate();
  const [showAllBanks, setShowAllBanks] = useState(false);
  const { items, remove, removePurchased } = useCart();
  const recoveryKey = "meiro.qpay.checkout."+userId;
  const paymentLock = useRef(false);
  const realMode = import.meta.env.VITE_QPAY_TEST_MODE === "true";
  type QPayment = {invoice_requested_at?: string | null;reconciliation_reason?: string | null;invoice_id: string | null; amount_mnt: number; status: string; qr_image: string | null; payment_url: string | null; expires_at?: string | null; bank_links?: {name:string;link:string;logo?:string}[]};
  const [qpay, setQpay] = useState<{order_id: string; order_status: string; manufacturing_lead_days?: number | null; approval_payment_deadline?: string | null; payment: QPayment | null} | null>(null);
  const [restoring, setRestoring] = useState(realMode);
  const [restoreFailed, setRestoreFailed] = useState(false);
  const [restoreRetry, setRestoreRetry] = useState(0);
  useEffect(() => {
    if (!realMode || !supabase) return;
    let active = true;
    const db = supabase;
    setRestoring(true); setRestoreFailed(false);
    void (async () => {
      try {
        const storedKey=localStorage.getItem(recoveryKey);
        const savedKey=storedKey && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(storedKey) ? storedKey : null;
        if(requestedOrder && !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(requestedOrder)) throw new Error("Invalid order");
        const pending=requestedOrder ? await db.from("orders").select("id,checkout_key,status").eq("user_id",userId).eq("payment_provider","qpay").eq("id",requestedOrder).maybeSingle() : await db.from("orders").select("id,checkout_key,status").eq("user_id",userId).eq("payment_provider","qpay").in("status",["pending_approval","pending_payment"]).order("created_at",{ascending:false}).limit(1).maybeSingle();
        if(pending.error)throw pending.error;
        if(requestedOrder && !pending.data)throw new Error("Order unavailable");
        const {data,error}=pending.data?pending:savedKey?await db.from("orders").select("id,checkout_key,status").eq("user_id",userId).eq("payment_provider","qpay").eq("checkout_key",savedKey).maybeSingle():pending;
        if(error) throw error;
        if(!active)return;
        if(newCheckout && data && ["paid","preparing","ready_to_ship","shipped","delivered","expired","cancelled"].includes(data.status)) {
          if(localStorage.getItem(recoveryKey)===data.checkout_key)localStorage.removeItem(recoveryKey);
          checkoutKey.current=null;
          setQpay(null);
          return;
        }
        if(data?.checkout_key && savedKey!==data.checkout_key && (!requestedOrder || ["pending_approval","pending_payment"].includes(data.status)))localStorage.setItem(recoveryKey,data.checkout_key);
        if(active) setRestoreFailed(false);
        if(data) {
          const result = await db.functions.invoke("qpay-order-status",{body:{order_id:data.id}});
          if(result.error) throw result.error;
          if(active) setQpay({...result.data, order_id:data.id});
        }
      } catch (error) {if(active) { console.warn("QPay recovery failed", error instanceof Error ? error.name : (error as {code?:string})?.code ?? "unknown"); setRestoreFailed(true); }}
      finally {if(active) setRestoring(false);}
    })();
    return ()=>{active=false;};
  },[realMode,userId,restoreRetry,recoveryKey,requestedOrder,newCheckout]);
  useEffect(()=>{if(!realMode)return;const sync=(e:StorageEvent)=>{if(e.key===recoveryKey&&!paymentLock.current)setRestoreRetry(v=>v+1);};window.addEventListener("storage",sync);return()=>window.removeEventListener("storage",sync);},[realMode,recoveryKey]);
  const checkoutKey = useRef<string | null>(null);
  const [payment, setPayment] = useState<{id: string; total_mnt: number; status: string; reservation_expires_at: string} | null>(null);
  const [paymentBusy, setPaymentBusy] = useState(false);
  const [paymentError, setPaymentError] = useState(false);
  const [address, setAddress] = useState<DeliveryAddress>({
    recipient_name: "",
    phone: "",
    city: "Ulaanbaatar",
    district: "",
    khoroo: 1,
    address_line: "",
    instructions: "",
  });
  const [source, setSource] = useState<AddressSource>("other");
  const [primaryAddress, setPrimaryAddress] = useState<DeliveryAddress | null>(
    null,
  );
  const [otherAddress, setOtherAddress] = useState<DeliveryAddress | null>(
    null,
  );
  const [preview, setPreview] = useState<CheckoutPreview | null>(null);
  const [loading, setLoading] = useState(true);
  const [addressLoading, setAddressLoading] = useState(true);
  const [addressError, setAddressError] = useState(false);
  const [previewError, setPreviewError] = useState(false);
  const [busy, setBusy] = useState(false);
  const [saveError, setSaveError] = useState(false);
  const [saved, setSaved] = useState(false);
  const [retry, setRetry] = useState(0);
  const [reviewing, setReviewing] = useState(false);
  const headingRef = useRef<HTMLHeadingElement>(null);

  useEffect(() => {
    if (reviewing) headingRef.current?.focus();
  }, [reviewing]);

  useEffect(() => {
    let active = true;
    setAddressLoading(true);
    setAddressError(false);
    setReviewing(false);
    loadDeliveryAddress(userId)
      .then((data) => {
        if (active) {
          setAddress(data.address);
          setSource(data.source);
          setPrimaryAddress(data.primaryAddress);
          setOtherAddress(data.otherAddress);
          setSaved(data.saved);
          setReviewing(data.saved);
        }
      })
      .catch(() => {
        if (active) setAddressError(true);
      })
      .finally(() => {
        if (active) setAddressLoading(false);
      });
    return () => {
      active = false;
    };
  }, [userId, retry]);
  useEffect(() => {
    let active = true;
    setLoading(true);
    setPreview(null);
    setPreviewError(false);
    if (!items.length) {
      setLoading(false);
      return;
    }
    checkoutPreview(items)
      .then((data) => {
        if (active) setPreview(data);
      })
      .catch(() => {
        if (active) setPreviewError(true);
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => {
      active = false;
    };
  }, [items, retry]);

  function change<K extends keyof DeliveryAddress>(
    field: K,
    value: DeliveryAddress[K],
  ) {
    setAddress((current) => ({ ...current, [field]: value }));
    if (source === "other")
      setOtherAddress((current) =>
        current ? { ...current, [field]: value } : null,
      );
    setSaved(false);
    setSaveError(false);
  }
  function chooseSource(next: AddressSource) {
    if (busy || next === source || (next === "primary" && !primaryAddress))
      return;
    if (source === "other") setOtherAddress(address);
    setSource(next);
    setAddress(
      next === "primary" ? primaryAddress! : (otherAddress ?? address),
    );
    setSaved(false);
    setSaveError(false);
    setReviewing(false);
  }
  async function save(event: FormEvent) {
    event.preventDefault();
    if (
      busy ||
      addressLoading ||
      addressError ||
      loading ||
      !preview ||
      previewError
    )
      return;
    if (
      !address.recipient_name.trim() ||
      !address.phone.trim() ||
      !address.address_line.trim() ||
      !deliveryDistricts.some((d) => d === address.district) ||
      !Number.isInteger(address.khoroo) ||
      address.khoroo < 1 ||
      address.khoroo > 100
    ) {
      setSaveError(true);
      return;
    }
    setBusy(true);
    setSaveError(false);
    setSaved(false);
    try {
      await saveDeliveryAddress(userId, address, source);
      setSaved(true);
      setReviewing(true);
    } catch {
      setSaveError(true);
    } finally {
      setBusy(false);
    }
  }
  async function startPayment() {
    if (!supabase || paymentLock.current || !saved || !preview?.all_items_available || preview.total_mnt == null) return;
    paymentLock.current = true;
    setPaymentBusy(true);
    setPaymentError(false);
    try {
      checkoutKey.current ??= crypto.randomUUID();
      if(realMode) {
        checkoutKey.current=localStorage.getItem(recoveryKey)??checkoutKey.current;
        const snapshotKey=recoveryKey+"."+checkoutKey.current;
        if(!localStorage.getItem(snapshotKey))localStorage.setItem(snapshotKey,JSON.stringify(items));
        localStorage.setItem(recoveryKey,checkoutKey.current);
        const result = await supabase.functions.invoke("qpay-create-invoice",{body:{checkout_key:checkoutKey.current,items,address}});
        if(result.error) {setRestoreRetry(v=>v+1); throw result.error;}
        setQpay(result.data);
        if(newCheckout && result.data?.order_id) navigate(`/checkout?order=${encodeURIComponent(result.data.order_id)}`, {replace:true});
        return;
      }
      const { data: id, error } = await supabase.rpc("meiro_create_mock_order", {p_items: items, p_address: address, p_key: checkoutKey.current});
      if (error) throw error;
      const result = await supabase.from("orders").select("id,total_mnt,status,reservation_expires_at").eq("id", id).single();
      if (result.error) throw result.error;
      setPayment(result.data);
    } catch { setPaymentError(true); }
    finally { paymentLock.current = false; setPaymentBusy(false); }
  }
  async function finishPayment(action: "paid" | "cancelled" | "expired") {
    if (!supabase || !payment || paymentLock.current) return;
    paymentLock.current = true;
    setPaymentBusy(true);
    setPaymentError(false);
    try {
      const {data, error} = await supabase.rpc("meiro_finish_mock_order", {p_order: payment.id, p_action: action});
      if (error) throw error;
      setPayment({...payment, status: data});
      if (data === "paid") items.forEach(remove);
    } catch { setPaymentError(true); }
    finally { paymentLock.current = false; setPaymentBusy(false); }
  }
  const qpayOrderId = qpay?.order_id;
  const qpayStatus = qpay?.payment?.status;
  const refunded = qpay?.payment?.reconciliation_reason === "late_payment_refunded";
  const latePayment = qpay?.payment?.reconciliation_reason === "late_payment_confirmed";
  const [clock,setClock]=useState(Date.now);
  useEffect(()=>{if(qpayStatus!=="pending")return;setClock(Date.now());const timer=setInterval(()=>setClock(Date.now()),1000);return()=>clearInterval(timer);},[qpayStatus]);
  const deadline=Date.parse(qpay?.payment?.expires_at??"");
  const remaining=Number.isFinite(deadline)?Math.max(0,Math.ceil((deadline-clock)/1000)):null;
  const canPay=qpayStatus==="pending"&&remaining!==null&&remaining>0;
  const refreshQpay = useCallback(async () => {
    if (!supabase || !qpayOrderId || paymentLock.current) return false;
    paymentLock.current = true;
    setPaymentBusy(true);
    try {
      const result = await supabase.functions.invoke("qpay-order-status", {body:{order_id:qpayOrderId}});
      if (result.error || !result.data?.payment) throw result.error ?? new Error("Missing payment");
      setQpay(current => current?.order_id === qpayOrderId ? {...current,...result.data} : current);
      setPaymentError(false);
      return true;
    } catch {setPaymentError(true); return false;}
    finally {paymentLock.current=false;setPaymentBusy(false);}
  }, [qpayOrderId]);
  const awaitingApproval = qpay?.order_status === "pending_approval";
  const awaitingInvoice = qpay?.order_status === "pending_payment" && !!qpay.manufacturing_lead_days
    && qpayStatus === "creating" && !qpay.payment?.invoice_requested_at;

  async function resumeApprovedPayment() {
    if (!supabase || !qpayOrderId || !awaitingInvoice || paymentLock.current) return;
    paymentLock.current = true;
    setPaymentBusy(true);
    setPaymentError(false);
    try {
      const result = await supabase.functions.invoke("qpay-create-invoice", {body:{order_id:qpayOrderId}});
      if (result.error) throw result.error;
      setQpay(result.data);
    } catch {
      setPaymentError(true);
    } finally {
      paymentLock.current = false;
      setPaymentBusy(false);
    }
  }
  useEffect(() => {
    if (!realMode || !qpayOrderId || (latePayment || refunded) || !["pending","creating","unknown","expired"].includes(qpayStatus??"")) return;
    let active = true;
    let timer: ReturnType<typeof setTimeout>;
    const slow = awaitingApproval || awaitingInvoice || qpayStatus==="expired";
    let delay = slow ? 60000 : 5000;
    const tick = async () => {
      if (!active) return;
      if (document.visibilityState === "visible") {
        const ok = await refreshQpay();
        delay = ok && !slow ? 5000 : Math.min(delay * 2, 60000);
      }
      if (active) timer = setTimeout(tick, delay);
    };
    timer = setTimeout(tick, delay);
    return () => {active=false;clearTimeout(timer);};
  }, [realMode,qpayOrderId,qpayStatus,latePayment,refunded,awaitingApproval,awaitingInvoice,refreshQpay]);

  const [cartCleaned,setCartCleaned]=useState(false);
  useEffect(()=>{
    if(!realMode||qpayStatus!=="paid"||!qpayOrderId||!supabase)return;
    let active=true;
    const db=supabase;
    void (async()=>{
      try {
        const {data:order,error}=await db.from("orders").select("checkout_key").eq("id",qpayOrderId).eq("user_id",userId).single();
        if(error||!order?.checkout_key)return;
        const key=recoveryKey+"."+order.checkout_key;
        const raw=localStorage.getItem(key);if(!raw)return;
        const snapshot:CartItem[]=JSON.parse(raw);if(!Array.isArray(snapshot))return;
        const lines=await db.from("order_items").select("product_id,variant_id,quantity").eq("order_id",qpayOrderId);
        if(lines.error||!lines.data||lines.data.length!==snapshot.length||!snapshot.every(item=>lines.data.some(line=>line.product_id===item.productId&&line.variant_id===item.variantId&&line.quantity===item.quantity)))return;
        if(!active)return;
        if(await removePurchased(snapshot)){localStorage.removeItem(key);if(active)setCartCleaned(true);}
      }catch{/* Preserve cart on any uncertainty. */}
    })();
    return()=>{active=false;};
  },[realMode,qpayStatus,qpayOrderId,userId,recoveryKey,removePurchased]);
  function leaveCompletedPayment() {
    const key=localStorage.getItem(recoveryKey);
    if(key && (qpayStatus!=="paid" || cartCleaned))localStorage.removeItem(recoveryKey+"."+key);
    localStorage.removeItem(recoveryKey);
    checkoutKey.current=null;
    setQpay(null);
    setRetry(v=>v+1);
  }
  if(realMode && (restoring || restoreFailed)) return <section className="page-shell checkout-page"><h1>QPay</h1><p role="status">{restoring?"Захиалгыг шалгаж байна…":"Захиалгыг шалгаж чадсангүй."}</p>{restoreFailed && <button className="button account-secondary" onClick={()=>setRestoreRetry(v=>v+1)}>Дахин шалгах</button>}</section>;
  if(qpay) {
    const p=qpay.payment;
    const raw=p?.qr_image?.replace(/^data:image\/png;base64,/,"") ?? "";
    const qr=/^[A-Za-z0-9+/]+={0,2}$/.test(raw)&&raw.startsWith("iVBOR")?"data:image/png;base64,"+raw:null;
    const banks=(p?.bank_links??[]).filter(b=>typeof b.link==="string"&&/^(https:\/\/|[a-z][a-z0-9+.-]*:\/\/)/i.test(b.link)&&!/^(javascript|data|file|blob|intent|vbscript):/i.test(b.link));
    const priority=[["khanbank","хаанбанк"],["socialpay","golomt","голомт"],["statebank","төрийнбанк"],["tradeanddevelopmentbank","tdb","ххб"],["xacbank","khasbank","хасбанк"],["qpaywallet","qpay"]];
    const rank=(name:string)=>{const normalized=name.toLowerCase().replace(/[\s_-]/g,"");const n=priority.findIndex(group=>group.some(v=>normalized.includes(v)));return n<0?99:n;};
    banks.sort((a,b)=>rank(a.name)-rank(b.name));
    return <section className="page-shell checkout-page qpay-page"><p className="eyebrow">MEIRO · STAGING</p><h1>QPay төлбөр</h1><div className="account-card qpay-card">
      <div className="qpay-summary"><p className="qpay-reference">Захиалга: {qpay.order_id}</p>{p && <div><p>{p.status==="paid"?"Төлсөн дүн":"Нийт төлөх"}</p><strong className="qpay-amount">{formatPrice(p.amount_mnt)}</strong></div>}{canPay && remaining!==null && <p className="qpay-countdown">Үлдсэн хугацаа: {Math.floor(remaining/60)}:{String(remaining%60).padStart(2,"0")}</p>}</div>
      <div className={`qpay-status ${p?.status==="paid"?"qpay-status-paid":canPay?"qpay-status-active":"qpay-status-wait"}`} role="status">
        <span className="qpay-status-symbol" aria-hidden="true">{p?.status==="paid"?"✓":canPay?"◷":"!"}</span>
        <div><strong>{awaitingApproval?"Үйлдвэрлэх боломжийг баталгаажуулж байна":awaitingInvoice?"Захиалга баталгаажлаа":p?.status==="cancelled" && !p.invoice_id?"Захиалгыг хүлээн авахаас татгалзсан":refunded?"Буцаан олголт бүртгэгдсэн":latePayment?"Төлбөр хүлээн авсан. Захиалгыг нягталж байна.":p?.status==="paid"?"Төлбөр баталгаажлаа":p?.status==="cancelled"?"Захиалга цуцлагдсан":p?.status==="expired"?"Хугацаа дууссан":canPay?"Төлбөр хүлээгдэж байна":"Банкны баталгаажуулалтыг хүлээж байна"}</strong>
        <p>{awaitingApproval?"Урлаач захиалгыг хянаж байна. Баталгаажсаны дараа төлбөр төлөх боломжтой.":awaitingInvoice?"Төлбөр төлөхдөө үйлдвэрлэх хугацааг шалгана уу.":refunded?"Таны төлбөрийн буцаан олголтыг бүртгэсэн байна.":latePayment?"Төлбөр хугацаа дууссаны дараа баталгаажсан. Дахин төлбөр хийхгүй байна уу. Бид захиалгыг нягталж байна.":p?.status==="paid"?"Таны захиалгыг хүлээн авлаа.":p?.status==="cancelled"||p?.status==="expired"?"Та дахин захиалах боломжтой.":canPay?"QR код уншуулах эсвэл банкны аппликейшн сонгоно уу.":"Төлбөрийн төлөв тодорхой болтол дахин төлбөр хийхгүй байна уу."}</p></div>
      </div>
      {qpay.manufacturing_lead_days && <p>Үйлдвэрлэх хугацаа: {qpay.manufacturing_lead_days} хоног</p>}
      {awaitingInvoice && <>
        {qpay.approval_payment_deadline && <p>Төлбөр эхлүүлэх эцсийн хугацаа: {new Date(qpay.approval_payment_deadline).toLocaleString("mn-MN", {timeZone:"Asia/Ulaanbaatar"})}</p>}
        <button className="button button-primary" disabled={paymentBusy || (qpay.approval_payment_deadline != null && Date.parse(qpay.approval_payment_deadline) <= Date.now())} onClick={() => void resumeApprovedPayment()}>QPay нэхэмжлэх үүсгэх</button>
      </>}
      {canPay && <div className="qpay-layout">
        {qr && <div className="qpay-qr"><h2>QR код уншуулах</h2><img src={qr} alt="QPay QR код" width={240} height={240}/></div>}
        {!!banks.length && <div className="qpay-apps"><h2>Банкны аппликейшн</h2><div className="qpay-bank-grid">{(showAllBanks?banks:banks.slice(0,6)).map((b,i)=><a key={i} className="qpay-bank" href={b.link} rel="noopener noreferrer"><BankLogo key={b.logo ?? b.name} logo={b.logo}/><span className="qpay-bank-name">{b.name}</span></a>)}</div>{banks.length>6&&<button type="button" className="button account-secondary" aria-expanded={showAllBanks} onClick={()=>setShowAllBanks(v=>!v)}>{showAllBanks?"Хураах":"Бусад аппликейшн"}</button>}</div>}
      </div>}
      {canPay && p?.payment_url?.startsWith("https://") && <a className="button button-primary" href={p.payment_url} target="_blank" rel="noopener noreferrer">Төлбөр төлөх</a>}
      {p?.status==="pending" && <p className="qpay-note">Та энэ хуудсыг хааж болно. Төлбөрийн төлөвийг автоматаар шалгана.</p>}
      {!latePayment && (p?.status==="cancelled"||p?.status==="expired") && <button className="button account-secondary" onClick={()=>{leaveCompletedPayment();navigate("/checkout?new=1",{replace:true});}}>Дахин захиалах</button>}
      {p?.status!=="paid" && <button className="button account-secondary" disabled={paymentBusy} onClick={()=>void refreshQpay()}>Төлөв шинэчлэх</button>}
      {paymentError && <p role="alert">Төлөв шалгаж чадсангүй.</p>}

      {p?.status==="paid" && <><p>{cartCleaned?"Төлсөн бүтээлүүдийг сагснаас хаслаа.":"Сагсаа шалгана уу. Төлсөн бүтээл үлдсэн байж болзошгүй. Шинээр нэмсэн бүтээлүүдийг автоматаар устгахгүй."}</p><Link to="/cart" onClick={leaveCompletedPayment}>Сагсаа шалгах</Link><Link to="/account/orders" onClick={leaveCompletedPayment}>Миний захиалгууд</Link></>}

      <Link to="/account">Миний бүртгэл</Link>
    </div></section>;
  }
  if (payment) return (
    <section className="page-shell cart-page checkout-page">
      <p className="eyebrow">MEIRO · STAGING</p>
      <h1>Туршилтын төлбөр</h1>
      <p>Зөвхөн туршилт. Бодит төлбөр хийхгүй.</p>
      <div className="account-card">
        <p>Нийт төлөх: {formatPrice(payment.total_mnt)}</p>
        <p>Захиалга: {payment.id}</p>
        <p>Төлөв: {orderStatuses[payment.status] ?? payment.status}</p>
        {payment.status === "pending_payment" && <>
          <p>Дуусах хугацаа: {new Date(payment.reservation_expires_at).toLocaleTimeString()}</p>
          <button className="button button-primary" disabled={paymentBusy} onClick={() => finishPayment("paid")}>Төлбөр төлснийг дуурайлгах</button>
          <button className="button account-secondary" disabled={paymentBusy} onClick={() => finishPayment("cancelled")}>Цуцлах</button>
          <button className="button account-secondary" disabled={paymentBusy} onClick={() => finishPayment("expired")}>Хугацаа шалгах</button>
        </>}
        {paymentError && <p role="alert">Үйлдэл амжилтгүй. Дахин оролдоно уу.</p>}
        <Link to="/account/orders">Миний захиалгууд →</Link>
        {payment.status !== "pending_payment" && payment.status !== "paid" && <button className="button account-secondary" onClick={() => {setPayment(null); checkoutKey.current=null; setRetry(v=>v+1);}}>Дахин захиалах</button>}
      </div>
    </section>
  );
  if (!items.length)
    return (
      <section className="page-shell cart-page">
        <h1>Захиалгын мэдээлэл</h1>
        <p>Таны сагс хоосон байна.</p>
        <Link className="text-link" to="/catalogue">
          Бүтээлүүд үзэх →
        </Link>
      </section>
    );
  return (
    <section className="page-shell cart-page checkout-page">
      <p className="eyebrow">MEIRO</p>
      <h1 ref={headingRef} tabIndex={-1}>
        {reviewing ? "Захиалгаа хянах" : "Захиалгын мэдээлэл"}
      </h1>
      <p className="checkout-steps" aria-label="Захиалгын алхмууд">
        <span aria-current={!reviewing ? "step" : undefined}>
          1. Хүргэлтийн хаяг
        </span>
        <span aria-current={reviewing ? "step" : undefined}>
          2. Захиалгаа хянах
        </span>
        <span>3. Төлбөр</span>
      </p>
      <Link className="text-link" to="/cart">
        Сагс руу буцах →
      </Link>
      <div className="cart-layout checkout-layout">
        <div className="account-card">
          <h2>Хүргэлтийн хаяг</h2>
          <p className="checkout-area">
            Одоогоор зөвхөн Улаанбаатар хотод хүргэнэ.
          </p>
          {!addressLoading && !addressError && (
            <fieldset className="checkout-address-choice" disabled={busy}>
              <legend>Хүргэлтийн хаяг сонгох</legend>
              <label>
                <input
                  type="radio"
                  name="address-source"
                  value="primary"
                  checked={source === "primary"}
                  disabled={!primaryAddress}
                  onChange={() => chooseSource("primary")}
                />{" "}
                Үндсэн хаягаар хүргүүлэх
              </label>
              <label>
                <input
                  type="radio"
                  name="address-source"
                  value="other"
                  checked={source === "other"}
                  onChange={() => chooseSource("other")}
                />{" "}
                Өөр хаягаар хүргүүлэх
              </label>
              {!primaryAddress && (
                <p>
                  <Link to="/account">
                    Миний мэдээлэл хэсэгт үндсэн хаягаа нэмэх →
                  </Link>
                </p>
              )}
            </fieldset>
          )}
          {reviewing ? (
            <>
              <dl className="checkout-address">
                <div>
                  <dt>Хүлээн авагч</dt>
                  <dd>{address.recipient_name}</dd>
                </div>
                <div>
                  <dt>Утасны дугаар</dt>
                  <dd>{address.phone}</dd>
                </div>
                <div>
                  <dt>Хот</dt>
                  <dd>Улаанбаатар</dd>
                </div>
                <div>
                  <dt>Дүүрэг, хороо</dt>
                  <dd>
                    {address.district}, {address.khoroo}-р хороо
                  </dd>
                </div>
                <div>
                  <dt>Дэлгэрэнгүй хаяг</dt>
                  <dd>{address.address_line}</dd>
                </div>
                {address.instructions.trim() && (
                  <div>
                    <dt>Нэмэлт тайлбар</dt>
                    <dd>{address.instructions}</dd>
                  </div>
                )}
              </dl>
              <button
                type="button"
                className="button account-secondary"
                onClick={() => setReviewing(false)}
              >
                Хаяг өөрчлөх
              </button>
              <p>Мэдээллээ шалгаад төлбөрийн алхам руу шилжинэ үү.</p>
            </>
          ) : addressLoading ? (
            <p role="status">Хаяг ачаалж байна…</p>
          ) : addressError ? (
            <>
              <p className="account-error" role="alert">
                Хаягийг ачаалж чадсангүй.
              </p>
              <button
                className="button account-secondary"
                onClick={() => setRetry((v) => v + 1)}
              >
                Дахин оролдох
              </button>
            </>
          ) : (
            <form className="account-form" onSubmit={save} aria-busy={busy}>
              <label htmlFor="delivery-name">
                Хүлээн авагчийн нэр
                <input
                  id="delivery-name"
                  autoComplete="name"
                  maxLength={200}
                  required
                  disabled={busy}
                  value={address.recipient_name}
                  onChange={(e) => change("recipient_name", e.target.value)}
                />
              </label>
              <label htmlFor="delivery-phone">
                Утасны дугаар
                <input
                  id="delivery-phone"
                  type="tel"
                  autoComplete="tel"
                  maxLength={40}
                  required
                  disabled={busy}
                  value={address.phone}
                  onChange={(e) => change("phone", e.target.value)}
                />
              </label>
              {source === "primary" ? (
                <div className="checkout-primary-address">
                  <p>
                    Улаанбаатар · {address.district}, {address.khoroo}-р хороо
                  </p>
                  <p>{address.address_line}</p>
                  {address.instructions && <p>{address.instructions}</p>}
                  <Link to="/account">Үндсэн хаягаа засах →</Link>
                </div>
              ) : (
                <>
                  <p>Хот: Улаанбаатар</p>
                  <label htmlFor="delivery-district">
                    Дүүрэг
                    <select
                      id="delivery-district"
                      autoComplete="address-level2"
                      required
                      disabled={busy}
                      value={address.district}
                      onChange={(e) => change("district", e.target.value)}
                    >
                      <option value="">Дүүргээ сонгоно уу</option>
                      {deliveryDistricts.map((d) => (
                        <option key={d} value={d}>
                          {d}
                        </option>
                      ))}
                    </select>
                  </label>
                  <label htmlFor="delivery-khoroo">
                    Хороо
                    <input
                      id="delivery-khoroo"
                      type="number"
                      min={1}
                      max={100}
                      step={1}
                      required
                      disabled={busy}
                      value={address.khoroo || ""}
                      onChange={(e) => change("khoroo", Number(e.target.value))}
                    />
                  </label>
                  <label htmlFor="delivery-address">
                    Дэлгэрэнгүй хаяг
                    <textarea
                      id="delivery-address"
                      autoComplete="street-address"
                      maxLength={1000}
                      required
                      disabled={busy}
                      value={address.address_line}
                      onChange={(e) => change("address_line", e.target.value)}
                      placeholder="Гудамж, байр, орц, давхар, тоот"
                    />
                  </label>
                  <label htmlFor="delivery-instructions">
                    Нэмэлт тайлбар (заавал биш)
                    <textarea
                      id="delivery-instructions"
                      maxLength={1000}
                      disabled={busy}
                      value={address.instructions}
                      onChange={(e) => change("instructions", e.target.value)}
                      placeholder="Орцны код, ойролцоох таних тэмдэг"
                    />
                  </label>
                </>
              )}
              {saveError && (
                <p className="account-error" role="alert">
                  Хаягийг хадгалж чадсангүй. Мэдээллээ шалгаад дахин оролдоно
                  уу.
                </p>
              )}
              {saved && (
                <p className="account-success" role="status">
                  Хаяг хадгалагдлаа. Захиалга үүсээгүй.
                </p>
              )}
              <button
                className="button account-secondary"
                type="submit"
                disabled={busy || loading || previewError || !preview}
              >
                {busy ? "Хадгалж байна…" : "Хадгалаад захиалгаа хянах"}
              </button>
            </form>
          )}
        </div>
        <aside className="cart-summary">
          <h2>Захиалгын тойм</h2>
          {reviewing && (
            <Link className="text-link" to="/cart">
              Бүтээл, тоо хэмжээ өөрчлөх →
            </Link>
          )}
          {loading ? (
            <p role="status">Үнэ, бэлэн байдлыг шалгаж байна…</p>
          ) : previewError ? (
            <>
              <p className="account-error" role="alert">
                Захиалгын тоймыг ачаалж чадсангүй.
              </p>
              <button
                className="button account-secondary"
                onClick={() => setRetry((v) => v + 1)}
              >
                Дахин оролдох
              </button>
            </>
          ) : (
            preview && (
              <>
                {preview.items.map((line) => (
                  <div className="checkout-line" key={line.variant_id}>
                    <strong>
                      {line.product_name ?? "Бүтээл одоогоор боломжгүй"}
                    </strong>
                    <p>
                      {line.variant_name} × {line.quantity}
                    </p>
                    {line.made_to_order && (
                      <p>
                        Захиалгаар урлана.
                        {line.lead_time_days != null &&
                          ` Урлах хугацаа: ${line.lead_time_days} хоног.`}
                      </p>
                    )}
                    {line.available ? (
                      <p>{formatPrice(line.line_total_mnt ?? null)}</p>
                    ) : (
                      <p className="account-error">
                        Энэ сонголт эсвэл тоо хэмжээ боломжгүй байна.
                      </p>
                    )}
                  </div>
                ))}
                <dl className="checkout-totals">
                  <div>
                    <dt>Бүтээлийн дүн</dt>
                    <dd>{formatPrice(preview.items_subtotal_mnt)}</dd>
                  </div>
                  <div>
                    <dt>Хүргэлт</dt>
                    <dd>
                      {preview.delivery_fee_mnt === null
                        ? "Тодорхой болоогүй"
                        : formatPrice(preview.delivery_fee_mnt)}
                    </dd>
                  </div>
                  <div>
                    <dt>Нийт төлөх</dt>
                    <dd>
                      {preview.total_mnt === null
                        ? "Тодорхой болоогүй"
                        : formatPrice(preview.total_mnt)}
                    </dd>
                  </div>
                </dl>
                {!preview.all_items_available && (
                  <p className="account-error">
                    Боломжгүй сонголтуудыг сагснаас хасах эсвэл тоог багасгана
                    уу.
                  </p>
                )}
              </>
            )
          )}
          {reviewing && (
            <>
              <p>STAGING — {realMode ? "QPay" : "Туршилтын төлбөр"}</p>
              {paymentError && <p role="alert">Захиалга үүсгэж чадсангүй. Дахин оролдоно уу.</p>}
              <button className="button button-primary" disabled={paymentBusy || busy || loading || !saved || !preview?.all_items_available || preview.total_mnt == null} onClick={startPayment} type="button">
                {realMode ? "Захиалга илгээх" : "Баталгаажуулаад төлбөр төлөх"}
              </button>
            </>
          )}
        </aside>
      </div>
    </section>
  );
}
