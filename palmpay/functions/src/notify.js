import { FieldValue } from "firebase-admin/firestore";

// Delayed alerts (RBI offline framework allows them after reconnect): an
// in-app notification doc always, plus FCM push when a token is registered.
export async function notify(db, uid, { title, body, data = {} }, messaging = null) {
  await db.collection("notifications").add({ uid, title, body, data, read: false, created_at: FieldValue.serverTimestamp() });
  if (!messaging) return;
  const token = (await db.collection("users").doc(uid).get()).data()?.fcm_token;
  if (!token) return;
  try {
    await messaging.send({ token, notification: { title, body }, data: Object.fromEntries(Object.entries(data).map(([k, v]) => [k, String(v)])) });
  } catch (e) {
    console.warn("fcm send failed", uid, e.code ?? e.message);
  }
}

export const rupees = (paise) => `₹${(paise / 100).toFixed(2)}`;
