"use strict";

for (const button of document.querySelectorAll("[data-confirm]")) {
  button.addEventListener("click", event => {
    if (!window.confirm(button.dataset.confirm)) event.preventDefault();
  });
}
for (const form of document.querySelectorAll("[data-auto-submit]")) form.requestSubmit();

const networkMode = document.querySelector("[data-network-mode]");
const networkFixed = document.querySelector("[data-network-fixed]");
if (networkMode && networkFixed) {
  const syncNetworkFixed = () => {
    const fixed = networkMode.value === "fixed";
    networkFixed.disabled = !fixed;
    networkFixed.required = fixed;
  };
  networkMode.addEventListener("change", syncNetworkFixed);
  syncNetworkFixed();
}

const decode = text => Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), c => c.charCodeAt(0));
const encode = bytes => btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

function matches(digest, bits) {
  let byte = 0;
  while (bits >= 8) {
    if (digest[byte++] !== 0) return false;
    bits -= 8;
  }
  return bits === 0 || ((digest[byte] >>> (8 - bits)) === 0);
}

async function solve(challenge) {
  const salt = decode(challenge.salt);
  const input = new Uint8Array(salt.length + 8);
  input.set(salt);
  const nonce = new DataView(input.buffer, salt.length, 8);
  const expires = challenge.expiresAt ? challenge.expiresAt * 1000 : Date.now() + 115000;
  for (let counter = 0n; Date.now() < expires; counter++) {
    nonce.setBigUint64(0, counter);
    const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", input));
    if (matches(hash, challenge.bits)) return encode(input.subarray(salt.length));
  }
  throw new Error("challenge expired");
}

async function getChallenge(form) {
  if (form.dataset.proofId) {
    return {id: form.dataset.proofId, salt: form.dataset.proofSalt, bits: Number(form.dataset.proofBits)};
  }
  const response = await fetch("/api/v1/pow/challenge", {
    method: "POST",
    headers: {"Content-Type": "application/json"},
    body: JSON.stringify({purpose: form.dataset.pow})
  });
  if (!response.ok) throw new Error("challenge unavailable");
  return response.json();
}

for (const form of document.querySelectorAll("[data-pow]")) {
  let working = false;
  form.addEventListener("submit", async event => {
    const answer = form.elements.namedItem("pow-nonce");
    if (answer.value) return;
    event.preventDefault();
    if (working) return;
    working = true;
    const status = form.querySelector("[data-proof-status]");
    status.textContent = "正在计算验证，请稍候…";
    try {
      const challenge = await getChallenge(form);
      answer.value = await solve(challenge);
      form.elements.namedItem("pow-id").value = challenge.id;
      form.requestSubmit(event.submitter);
    } catch {
      status.textContent = "验证暂不可用，请刷新页面后重试。";
    } finally {
      working = false;
    }
  });
}

for (const button of document.querySelectorAll("[data-copy]")) {
  button.addEventListener("click", async () => {
    const field = document.getElementById(button.dataset.copy);
    const status = button.nextElementSibling;
    const copyable = field instanceof HTMLTextAreaElement || (field instanceof HTMLInputElement && field.readOnly);
    if (!copyable || !status) return;
    try {
      await navigator.clipboard.writeText(field.value);
      status.textContent = "已复制";
    } catch {
      field.focus();
      field.select();
      status.textContent = "已选中文本，请使用系统复制命令。";
    }
  });
}

for (const button of document.querySelectorAll("[data-open-enrollment]")) {
  const dialog = document.getElementById(button.dataset.openEnrollment);
  if (!(dialog instanceof HTMLDialogElement)) continue;
  button.addEventListener("click", () => dialog.showModal());
  dialog.querySelector("[data-close-enrollment]").addEventListener("click", () => dialog.close());
}

for (const form of document.querySelectorAll("[data-node-enrollment]")) {
  form.addEventListener("submit", async event => {
    event.preventDefault();
    const button = form.querySelector('button[type="submit"]');
    const status = form.querySelector("[data-enrollment-status]");
    const result = form.querySelector("[data-enrollment-result]");
    const command = form.querySelector("[data-enrollment-command]");
    const fields = new URLSearchParams(new FormData(form));
    const migrating = fields.get("migrate") === "1";
    button.disabled = true;
    result.hidden = true;
    command.value = "";
    status.textContent = "";
    try {
      const reply = await fetch(form.getAttribute("action"), {
        method: "POST",
        body: fields,
        redirect: "error",
      });
      if (!reply.ok) throw new Error("enrollment");
      const data = await reply.json();
      command.value = data.command;
      result.hidden = false;
      status.textContent = migrating ? "迁移命令已生成。" : "安装命令已生成。";
    } catch {
      status.textContent = migrating
        ? "无法生成迁移命令。请核对已登记的节点标识、TLS 地址和管理员会话。"
        : "无法生成命令。请检查字段、管理员会话和已配置的 HTTPS 管理地址。";
    } finally {
      button.disabled = false;
    }
  });
}

const upgradeRoot = document.querySelector("[data-upgrade-root]");
if (upgradeRoot && upgradeRoot.dataset.busy === "true") {
  const initialVersion = upgradeRoot.dataset.localVersion || "";
  const initialDigest = upgradeRoot.dataset.runningDigest || "";
  const banner = upgradeRoot.querySelector("[data-upgrade-banner]");
  const heading = upgradeRoot.querySelector("[data-upgrade-heading]");
  const message = upgradeRoot.querySelector("[data-upgrade-message]");
  const badge = upgradeRoot.querySelector("[data-upgrade-badge]");
  const stepOrder = ["pulling", "recreating", "verifying", "done"];
  let sawRestartGap = false;

  const setActiveStep = state => {
    const idx = stepOrder.indexOf(state === "rolling_back" ? "verifying" : state);
    for (const item of upgradeRoot.querySelectorAll("[data-step]")) {
      const itemIdx = stepOrder.indexOf(item.dataset.step);
      item.classList.remove("is-current", "is-done");
      if (idx >= 0 && itemIdx < idx) item.classList.add("is-done");
      else if (idx >= 0 && itemIdx === idx) item.classList.add("is-current");
    }
  };

  const pollUpgrade = async () => {
    try {
      const res = await fetch("/admin/upgrade/status", {
        headers: {"Accept": "application/json"},
        cache: "no-store"
      });
      if (!res.ok) throw new Error("unavailable");
      const snap = await res.json();
      if (banner) banner.hidden = false;
      const daemon = snap.daemon || {};
      if (snap.daemonBusy) {
        if (heading) heading.textContent = "正在执行容器软升级";
        if (message && daemon.message) message.textContent = daemon.message;
        if (badge) {
          const labels = {pulling: "拉取镜像", recreating: "切换容器", verifying: "健康检查", rolling_back: "自动回滚"};
          badge.textContent = labels[daemon.state] || "升级中";
        }
        setActiveStep(daemon.state || "pulling");
        window.setTimeout(pollUpgrade, 1500);
        return;
      }
      const switched = sawRestartGap ||
        (snap.localVersion && snap.localVersion !== initialVersion) ||
        (snap.runningDigest && snap.runningDigest !== initialDigest) ||
        daemon.lastResult === "succeeded" ||
        daemon.lastResult === "rolled_back" ||
        daemon.lastResult === "failed";
      if (switched) {
        const ok = daemon.lastResult === "succeeded" ||
          (snap.localVersion && snap.localVersion !== initialVersion) ||
          (snap.runningDigest && snap.runningDigest !== initialDigest);
        if (ok) {
          setActiveStep("done");
          window.location.assign("/admin/upgrade?upgraded=1");
        } else {
          window.location.assign("/admin/upgrade");
        }
        return;
      }
    } catch {
      sawRestartGap = true;
      if (banner) banner.hidden = false;
      if (heading) heading.textContent = "正在平滑重启并验证新容器";
      if (message) message.textContent = "服务容器正在切换并进行健康检查，待新实例就绪后将自动恢复页面…";
      if (badge) badge.textContent = "实例切换中";
      setActiveStep("verifying");
    }
    window.setTimeout(pollUpgrade, 1500);
  };

  window.setTimeout(pollUpgrade, 1200);
}
