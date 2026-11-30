self.addEventListener("push", (event) => {
  let notice;
  try { notice = event.data?.json().notice; } catch {}
  event.waitUntil(self.registration.showNotification("Painel Coamo", {
    body: "Você tem um novo aviso. Toque para abrir a caixa de avisos.",
    icon: "/coamo-app-192.png",
    tag: typeof notice === "string" ? "coamo-" + notice : "coamo-aviso",
  }));
});

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  event.waitUntil((async () => {
    const windows = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
    const panel = windows.find((client) => new URL(client.url).origin === self.location.origin);
    if (panel) {
      await panel.focus();
      panel.postMessage({ type: "coamo:open-inbox" });
      return;
    }
    await self.clients.openWindow("/?avisos=1");
  })());
});
