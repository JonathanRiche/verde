(() => {
  'use strict';
  const $ = (selector) => document.querySelector(selector);
  const main = $('main');
  const status = $('#status');
  const start = $('#start');
  // What the page shows while it waits, so that a phone that drops the tab in the
  // background can go on. Nothing in it lets anyone in.
  const STORED = 'verde.web.signin';
  const POLL_MS = 2000;
  // An approval can still be fetched for a while after the time to answer.
  const GRACE_MS = 10000;
  const MESSAGES = {
    sign_in_rate_limited: 'Too many tries. Wait five minutes and try again.',
    too_many_sign_ins: 'Two other browsers are already waiting. Answer them in Verde first.',
    sign_in_queue_full: 'Too many browsers are waiting. Try again in a few minutes.',
    sign_in_unsupported: 'Verde on this computer is too old for this. Update it, or use the host token.',
    gateway_not_recognized: "Verde and its web service on this computer don't belong together. Quit Verde there and open it again, or use the host token.",
    daemon_unavailable: "Verde isn't answering on this computer. Try again in a moment.",
    tailscale_identity_required: "Tailscale doesn't say who uses this device. Use the host token instead.",
  };
  let waiting = null;
  let pollTimer = 0;
  let clockTimer = 0;
  /// The status request that is under way: its answer can also clear the cookie
  /// of a request made after it, so nothing new is asked before it is back.
  let polling = null;

  const post = (path, body) => fetch(path, {
    method: 'POST',
    credentials: 'same-origin',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body ?? {}),
    signal: AbortSignal.timeout(15000),
  });
  const errorOf = async (response) => {
    const answer = await response.json().catch(() => null);
    return answer && typeof answer.error === 'string' ? answer.error : '';
  };
  const enter = () => {
    sessionStorage.removeItem(STORED);
    window.location.replace('/');
  };

  // The cookies are what counts: an approval may arrive in the very last moment,
  // or in another tab of this browser.
  const signedIn = () => fetch('/api/status', { credentials: 'same-origin', cache: 'no-store' })
    .then((response) => response.ok, () => false);
  /// This request is over, unless it turns out that it was approved.
  const over = async (asked, message) => {
    if (await signedIn()) return enter();
    if (waiting === asked) stop(message);
  };

  const stop = (message) => {
    waiting = null;
    window.clearTimeout(pollTimer);
    window.clearInterval(clockTimer);
    sessionStorage.removeItem(STORED);
    $('#wait').hidden = true;
    $('#ask').hidden = false;
    start.disabled = false;
    start.textContent = message ? 'Try again' : 'Approve in Verde';
    status.textContent = message;
    start.focus();
  };

  const tick = () => {
    if (!waiting) return;
    const seconds = Math.max(0, Math.ceil((waiting.until - Date.now()) / 1000));
    $('#left').textContent = `Expires in ${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`;
    // Ask once more: the computer's clock decides, and it may have been answered.
    if (seconds === 0 && !waiting.last) {
      waiting.last = true;
      poll();
    }
  };

  const poll = () => {
    window.clearTimeout(pollTimer);
    if (!waiting) return null;
    polling ??= ask().finally(() => { polling = null; });
    return polling;
  };

  const ask = async () => {
    const asked = waiting;
    try {
      const response = await post('/auth/signin/status');
      const answer = response.ok ? await response.json() : null;
      // Cancelled meanwhile: who cancelled has to know that it was a yes.
      if (waiting !== asked) return answer?.status === 'approved';
      if (answer) {
        if (answer.status === 'approved') return enter();
        if (answer.status === 'denied') return await over(asked, 'This sign-in was denied.');
        if (answer.status === 'expired') return await over(asked, 'Nobody answered in time.');
      } else if (response.status === 404) {
        return await over(asked, 'This sign-in is over.');
      } else if (response.status === 502) {
        return await over(asked, "The sign-in was approved but didn't finish. Try again.");
      }
    } catch {
      // Offline for a moment: the clock ends it.
    }
    if (waiting !== asked) return;
    if (asked.until + GRACE_MS < Date.now()) return stop('Nobody answered in time.');
    pollTimer = window.setTimeout(poll, POLL_MS);
  };

  const wait = (request) => {
    waiting = request;
    status.textContent = '';
    $('#code').textContent = request.match_code;
    $('#code').setAttribute('aria-label', request.match_code.split('').join(' '));
    const phone = window.matchMedia('(pointer: coarse)').matches;
    $('#open').hidden = !phone;
    $('#open').href = request.link;
    $('#scan').open = !phone;
    // Four empty modules around it, as readers need.
    const size = request.qr.size + 8;
    $('#qr').setAttribute('viewBox', `-4 -4 ${size} ${size}`);
    $('#qr path').setAttribute('d', request.qr.path);
    $('#ask').hidden = true;
    $('#wait').hidden = false;
    tick();
    clockTimer = window.setInterval(tick, 1000);
    pollTimer = window.setTimeout(poll, POLL_MS);
  };

  start.addEventListener('click', async () => {
    start.disabled = true;
    status.textContent = '';
    try {
      const response = await post('/auth/signin/request', { remember: $('#remember').checked });
      if (!response.ok) return stop(MESSAGES[await errorOf(response)] ?? "Verde couldn't ask for approval. Try again.");
      const answer = await response.json();
      const request = { match_code: answer.match_code, link: answer.link, qr: answer.qr, until: Date.now() + answer.expires_in_ms };
      sessionStorage.setItem(STORED, JSON.stringify(request));
      wait(request);
      $('#waiting').focus();
    } catch {
      stop("Verde can't be reached. Check your connection and try again.");
    }
  });
  $('#cancel').addEventListener('click', async () => {
    const cancel = $('#cancel');
    cancel.disabled = true;
    waiting = null;
    window.clearTimeout(pollTimer);
    // Approved while this was pressed: the last word is no.
    const approved = await polling;
    const cancelled = await post('/auth/signin/cancel').then((response) => response.ok, () => false);
    const undone = !approved || await post('/auth/signout').then((response) => response.ok, () => false);
    cancel.disabled = false;
    if (!undone) return stop("It was approved just before, and Verde couldn't undo that. Open Verde and sign out in Settings.");
    stop(cancelled ? '' : "Verde can't be reached. The request ends by itself in a few minutes.");
  });
  document.addEventListener('visibilitychange', () => {
    if (!document.hidden) poll();
  });

  const form = $('#login');
  const input = $('#token');
  const submit = form.querySelector('button');
  form.addEventListener('submit', async (event) => {
    event.preventDefault();
    submit.disabled = true;
    status.textContent = '';
    const token = input.value;
    input.value = '';
    try {
      const response = await post('/auth/session', { token });
      if (response.ok) return enter();
      status.textContent = response.status === 429 ? 'Too many tries. Wait five minutes and try again.' : 'The host token is wrong.';
    } catch {
      status.textContent = "Verde can't be reached. Check your connection and try again.";
    } finally {
      submit.disabled = false;
    }
    input.focus();
  });

  const stored = () => {
    try {
      const request = JSON.parse(sessionStorage.getItem(STORED) ?? 'null');
      return request && request.until + GRACE_MS > Date.now() && request.qr ? { ...request, last: false } : null;
    } catch {
      return null;
    }
  };
  const open = async () => {
    if (main.dataset.approval !== 'yes') {
      $('#advanced').open = true;
      input.focus();
      return;
    }
    const request = stored();
    if (request) {
      wait(request);
      return poll();
    }
    // A browser that was kept signed in comes back by itself.
    start.disabled = true;
    try {
      const response = await post('/auth/signin/resume');
      if (response.ok && (await response.json()).signed_in) return enter();
    } catch {
      // Asking says what is wrong.
    }
    start.disabled = false;
  };
  open();
})();
