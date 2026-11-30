const webPushPublicKey = "BOaVbw2dmwYlPgc2qIBi0FW03nyNp8VmEDg84uBwj4ndo84e7SNxk94IS6gmrY38TnSA7ZtWtgnj8xRGgqZ1fbM";
const pushSettings = document.getElementById("profile-push");
const pushButton = document.getElementById("profile-push-toggle");
const pushStatus = document.getElementById("profile-push-status");
const pushSupported = "serviceWorker" in navigator && "PushManager" in window && "Notification" in window;
let pushRegistration;
let pushBusy = false;
let pushEnabled = false;
let wantsInbox = new URL(location.href).searchParams.get("avisos") === "1";

function openPushInbox() {
  if (!accessProfile || !wantsInbox) return;
  wantsInbox = false;
  const url = new URL(location.href);
  url.searchParams.delete("avisos");
  history.replaceState(null, "", url);
  openProfile(true);
}

async function refreshPushPreference() {
  const profile = accessProfile;
  if (!profile || !pushRegistration || pushBusy) return;
  try {
    const subscription = await pushRegistration.pushManager.getSubscription();
    const active = subscription && Notification.permission === "granted"
      ? await supabaseClient.rpc("panel_web_push_status", { push_endpoint: subscription.endpoint })
      : null;
    if (accessProfile !== profile) return;
    pushEnabled = active?.data === true;
    pushButton.textContent = pushEnabled ? "Desativar neste aparelho" : "Ativar neste aparelho";
    pushStatus.textContent = active?.error
      ? "Não foi possível consultar as notificações."
      : Notification.permission === "denied"
      ? "Permita as notificações nos ajustes do aparelho."
      : pushEnabled ? "Notificações ativadas neste aparelho." : "";
    pushButton.disabled = Notification.permission === "denied";
  } catch {
    pushStatus.textContent = "Não foi possível consultar as notificações.";
  }
}

async function disablePanelPush() {
  if (!pushRegistration) return;
  const subscription = await pushRegistration.pushManager.getSubscription();
  if (!subscription) return;
  const result = await Promise.allSettled([
    subscription.unsubscribe(),
    supabaseClient.rpc("panel_web_push_remove", { push_endpoint: subscription.endpoint }),
  ]);
  if (!result.some((entry, index) => entry.status === "fulfilled" && (index ? !entry.value.error : entry.value))) {
    throw new Error("Não foi possível remover a inscrição");
  }
}

function pushApplicationKey() {
  const key = webPushPublicKey.replace(/-/g, "+").replace(/_/g, "/");
  return Uint8Array.from(atob(key.padEnd(Math.ceil(key.length / 4) * 4, "=")), (char) => char.charCodeAt(0));
}

pushButton.onclick = async () => {
  const profile = accessProfile;
  if (!profile || !pushRegistration || pushBusy) return;
  pushBusy = true;
  pushButton.disabled = true;
  try {
    if (pushEnabled) {
      await disablePanelPush();
    } else {
      // Safari exige que subscribe seja chamado a partir do toque.
      const subscription = await pushRegistration.pushManager.subscribe({
        userVisibleOnly: true, applicationServerKey: pushApplicationKey(),
      });
      if (accessProfile !== profile) {
        await subscription.unsubscribe();
        return;
      }
      const { endpoint, keys } = subscription.toJSON();
      const { error } = await supabaseClient.rpc("panel_web_push_register", {
        push_endpoint: endpoint, push_p256dh: keys.p256dh, push_auth: keys.auth,
      });
      if (error) throw error;
    }
    pushBusy = false;
    await refreshPushPreference();
  } catch {
    pushStatus.textContent = Notification.permission === "denied"
      ? "As notificações ficaram bloqueadas nos ajustes deste aparelho."
      : "Não foi possível alterar as notificações. Tente novamente.";
  } finally {
    pushBusy = false;
    pushButton.disabled = Notification.permission === "denied";
  }
};

if (/^[A-Za-z0-9_-]{87}$/.test(webPushPublicKey)) {
  pushSettings.hidden = false;
  if (pushSupported) {
    navigator.serviceWorker.addEventListener("message", (event) => {
      if (event.data?.type === "coamo:open-inbox") {
        wantsInbox = true;
        openPushInbox();
      }
    });
    void navigator.serviceWorker.register("/panel-sw.js").then(() => navigator.serviceWorker.ready)
      .then((registration) => {
        pushRegistration = registration;
        void refreshPushPreference();
      }).catch(() => { pushStatus.textContent = "Notificações indisponíveis neste navegador."; });
  } else {
    pushStatus.textContent = "No iPhone, adicione o painel à Tela de Início e abra pelo ícone para ativar.";
  }
}

window.addEventListener("coamo:access-ready", () => {
  if (wantsInbox) queueMicrotask(openPushInbox);
  void refreshPushPreference();
});
