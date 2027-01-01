(() => {
  const form = document.getElementById('login-form');
  const input = document.getElementById('token-input');
  const errEl = document.getElementById('login-error');
  const btn = document.getElementById('login-submit');
  if (!form || !input || !errEl || !btn) return;

  function showErr(msg) {
    errEl.textContent = msg;
    errEl.hidden = !msg;
  }

  form.addEventListener('submit', async (ev) => {
    ev.preventDefault();
    const token = input.value.trim();
    if (!token) {
      showErr('Enter an access token.');
      input.focus();
      return;
    }
    showErr('');
    btn.disabled = true;
    try {
      const resp = await fetch('/api/auth/login', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ token }),
      });
      if (resp.ok) {
        window.location.replace('/');
        return;
      }
      let msg = 'Authentication failed (HTTP ' + resp.status + ')';
      try {
        const data = await resp.json();
        if (data && data.error) msg = data.error;
      } catch (_) {}
      showErr(msg);
      input.select();
    } catch (e) {
      showErr('Network error: ' + String(e));
    } finally {
      btn.disabled = false;
    }
  });
})();
