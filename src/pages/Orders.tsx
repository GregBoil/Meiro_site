import { useEffect, useState } from "react";
import { Link, useSearchParams } from "react-router-dom";
import { useAuth } from "../auth/AuthProvider";
import RequireUser from "../components/RequireUser";
import { formatPrice } from "../data/products";
import { decideManufacturing, loadOrders, orderStatuses, type Order } from "../services/orders";

export default function Orders() {
  const { session } = useAuth();
  return (
    <RequireUser>
      {session && (
        <OrderHistory key={session.user.id} userId={session.user.id} />
      )}
    </RequireUser>
  );
}
export function OrderHistory({
  userId,
  admin = false,
}: {
  userId?: string;
  admin?: boolean;
}) {
  const [searchParams] = useSearchParams();
  const pendingApprovalOnly = admin && searchParams.get("status") === "pending_approval";
  const [orders, setOrders] = useState<Order[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState(false);
  const [retry, setRetry] = useState(0);
  useEffect(() => {
    let active = true;
    setLoading(true);
    setError(false);
    setOrders([]);
    loadOrders(userId, pendingApprovalOnly)
      .then((data) => {
        if (active) setOrders(data);
      })
      .catch(() => {
        if (active) setError(true);
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => {
      active = false;
    };
  }, [userId, retry, pendingApprovalOnly]);
  return (
    <section className={admin ? "admin-content" : "page-shell cart-page"}>
      <p className={admin ? "admin-kicker" : "eyebrow"}>
        {admin ? "MEIRO / ADMIN" : "MEIRO"}
      </p>
      <h1>{admin ? "Захиалгууд" : "Миний захиалгууд"}</h1>
      {admin && import.meta.env.VITE_QPAY_TEST_MODE === "true" && (
        <Link className="text-link" to={pendingApprovalOnly ? "/admin/orders" : "/admin/orders?status=pending_approval"}>
          {pendingApprovalOnly ? "Бүх захиалгыг харах" : "Урлаачийн шийдвэр хүлээж буй захиалгууд"}
        </Link>
      )}
      {!admin && (
        <Link className="text-link" to="/account">
          Миний бүртгэл →
        </Link>
      )}
      {loading ? (
        <p role="status">Уншиж байна…</p>
      ) : error ? (
        <>
          <p className="account-error" role="alert">
            Захиалгуудыг ачаалж чадсангүй.
          </p>
          <button
            className="button account-secondary"
            onClick={() => setRetry((v) => v + 1)}
          >
            Дахин оролдох
          </button>
        </>
      ) : !orders.length ? (
        <p className="orders-empty">Одоогоор захиалга байхгүй байна.</p>
      ) : (
        <div className="orders-list">
          {orders.map((order) => (
            <article className="order-card" key={order.id}>
              <div className="order-heading">
                <h2>#{order.id.slice(0, 8).toUpperCase()}</h2>
                <span>
                  {order.status === "cancelled" && order.manufacturing_decided_at && order.manufacturing_lead_days == null
                    ? "Урлаач захиалгыг хүлээн авахаас татгалзсан"
                    : orderStatuses[order.status] ?? "Төлөв шинэчлэгдэж байна"}
                </span>
              </div>
              <p>
                {new Intl.DateTimeFormat("mn-MN", {
                  dateStyle: "medium",
                  timeZone: "Asia/Ulaanbaatar",
                }).format(new Date(order.created_at))}
              </p>
              <ul>
                {order.order_items.map((item) => (
                  <li key={item.id}>
                    {item.product_name} · {item.variant_name} × {item.quantity}{" "}
                    — {formatPrice(item.line_total_mnt)}
                    {item.made_to_order && (admin && order.status === "pending_approval" && item.reserved_quantity != null
                      ? ` · Нөөцөлсөн: ${item.reserved_quantity} · Үйлдвэрлэх: ${item.quantity - item.reserved_quantity}`
                      : " · Үйлдвэрлэнэ")}
                  </li>
                ))}
              </ul>
              <strong>Нийт: {formatPrice(order.total_mnt)}</strong>
              <p>
                Хүргэлт: Улаанбаатар, {order.district}, {order.khoroo}-р хороо,{" "}
                {order.address_line}
              </p>
              {admin && (
                <>
                  <p>
                    Хүлээн авагч: {order.recipient_name} · {order.phone}
                  </p>
                  {order.instructions && <p>{order.instructions}</p>}
                </>
              )}
              {order.manufacturing_lead_days && <p>Үйлдвэрлэх хугацаа: {order.manufacturing_lead_days} хоног</p>}
              {admin && order.status === "pending_approval" && (
                <ManufacturingDecision orderId={order.id} onDecided={() => setRetry(v => v + 1)} />
              )}
              {!admin && import.meta.env.VITE_QPAY_TEST_MODE === "true" && order.payment_provider === "qpay" && ["pending_approval","pending_payment","expired","cancelled"].includes(order.status) && (
                <Link className="button button-primary" to={`/checkout?order=${encodeURIComponent(order.id)}`}>
                  {order.status === "pending_payment" ? "Төлбөр үргэлжлүүлэх →" : "Төлбөрийн мэдээлэл харах →"}
                </Link>
              )}
              {order.tracking_number && (
                <p>Хүргэлтийн дугаар: {order.tracking_number}</p>
              )}
            </article>
          ))}
        </div>
      )}
    </section>
  );
}

function ManufacturingDecision({orderId, onDecided}: {orderId: string; onDecided: () => void}) {
  const [days, setDays] = useState("7");
  const [rejecting, setRejecting] = useState(false);
  const [busy, setBusy] = useState(false);
  const [decisionError, setDecisionError] = useState<"unavailable" | "other" | null>(null);

  async function submit(leadDays: number | null) {
    setBusy(true);
    setDecisionError(null);
    try {
      await decideManufacturing(orderId, leadDays);
      onDecided();
    } catch (error) {
      setDecisionError((error as { message?: string })?.message === "Manufacturing no longer available" ? "unavailable" : "other");
    } finally {
      setBusy(false);
    }
  }

  return (
    <form onSubmit={(event) => {
      event.preventDefault();
      if (!busy) void submit(rejecting ? null : Number(days));
    }}>
      <fieldset disabled={busy}>
        <legend>Үйлдвэрлэх захиалга</legend>
        {rejecting ? <>
          <p>Энэ захиалгыг хүлээн авахаас татгалзах уу?</p>
          <button type="submit">Татгалзахыг баталгаажуулах</button>
          <button type="button" onClick={() => setRejecting(false)}>Буцах</button>
        </> : <>
          <label>Үйлдвэрлэх хугацаа (хоног)
            <input required type="number" min={1} max={365} value={days} onChange={(event) => setDays(event.target.value)} />
          </label>
          <button type="submit">Захиалга хүлээн авах</button>
          <button type="button" onClick={() => setRejecting(true)}>Татгалзах</button>
        </>}
      </fieldset>
      {decisionError && <p role="alert">{decisionError === "unavailable" ? "Энэ захиалгын зарим бүтээлийг одоо үйлдвэрлэх боломжгүй байна. Бүтээгдэхүүний тохиргоог шалгах эсвэл захиалгаас татгалзана уу." : "Шийдвэрийг хадгалж чадсангүй. Захиалгын төлөвийг шалгана уу."}</p>}
    </form>
  );
}
