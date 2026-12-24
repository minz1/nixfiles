"use strict";

const csrf = document.querySelector('meta[name="csrf"]')?.content ?? "";

function decode(text) {
  const binary = atob(text.replaceAll("-", "+").replaceAll("_", "/"));
  return Uint8Array.from(binary, (c) => c.charCodeAt(0));
}

function encode(buffer) {
  const binary = Array.from(new Uint8Array(buffer), (b) => String.fromCharCode(b)).join("");
  return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
}

async function post(path, body) {
  const response = await fetch(path, {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-CSRF-Token": csrf },
    body: JSON.stringify(body),
  });
  const reply = await response.json();
  if (!response.ok) {
    throw new Error(reply.error);
  }
  return reply;
}

function withIDs(list) {
  return (list ?? []).map((item) => ({ ...item, id: decode(item.id) }));
}

async function assert(button) {
  const base = button.dataset.path;
  const { ceremony, public_key } = await post(base + "/options", { digest: button.dataset.digest });
  const made = await navigator.credentials.get({
    publicKey: {
      ...public_key,
      challenge: decode(public_key.challenge),
      allowCredentials: withIDs(public_key.allowCredentials),
    },
  });
  const response = {
    clientDataJSON: encode(made.response.clientDataJSON),
    authenticatorData: encode(made.response.authenticatorData),
    signature: encode(made.response.signature),
  };
  if (made.response.userHandle?.byteLength) {
    response.userHandle = encode(made.response.userHandle);
  }
  await post(button.dataset.finish, {
    ceremony,
    credential: { id: made.id, rawId: encode(made.rawId), type: made.type, response },
  });
  location.reload();
}

async function enrol() {
  const label = document.querySelector("#label").value.trim();
  const { ceremony, public_key } = await post("/enroll/options", {});
  const made = await navigator.credentials.create({
    publicKey: {
      ...public_key,
      challenge: decode(public_key.challenge),
      user: { ...public_key.user, id: decode(public_key.user.id) },
      excludeCredentials: withIDs(public_key.excludeCredentials),
    },
  });
  const { entry } = await post("/enroll", {
    ceremony,
    label,
    credential: {
      id: made.id,
      rawId: encode(made.rawId),
      type: made.type,
      response: {
        clientDataJSON: encode(made.response.clientDataJSON),
        attestationObject: encode(made.response.attestationObject),
      },
    },
  });
  document.querySelector("#entry").textContent = JSON.stringify(entry, null, 2);
  document.querySelector("#result").hidden = false;
}

async function run(button, work) {
  const message = document.querySelector("#error");
  message.textContent = "";
  button.disabled = true;
  try {
    await work(button);
  } catch (error) {
    message.textContent = error.name === "NotAllowedError" ? "The passkey was cancelled or timed out." : error.message;
  } finally {
    button.disabled = false;
  }
}

for (const button of document.querySelectorAll("[data-finish]")) {
  button.addEventListener("click", () => run(button, assert));
}

document.querySelector("#enrol")?.addEventListener("click", (e) => run(e.currentTarget, enrol));

for (const time of document.querySelectorAll("time")) {
  time.textContent = new Date(time.dateTime).toLocaleString();
}
