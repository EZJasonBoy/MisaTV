// MisaTV 手机协助页面：只提交限定动作，不展示电视配置、历史或路径。
//
// 约定（与 B 的 TvAssist 服务一致）：
//   GET  state   -> TvAssistSessionState（phone 字段）
//   POST apply   -> 提交 sessionId/secret 或 shortCode，返回 state/response
//   POST action  -> TvAssistRequest，返回 TvAssistResponse
// 页面不缓存未执行按键；断线/结束/过期后不再自动重放。
// preview=1 仅用于界面截图与演示，使用固定展示码，不连接任何服务。
(() => {
  'use strict';

  const PROTOCOL = '1';
  const MAX_SEARCH = 80;
  const MAX_URL = 2048;
  const ENDPOINTS = Object.freeze({ state: 'state', apply: 'apply', action: 'action' });
  const params = new URLSearchParams(window.location.search);
  const hashParams = new URLSearchParams(
    window.location.hash.replace(/^#/, ''),
  );
  const preview = params.get('preview') === '1';
  const pairingValue = (key) => params.get(key) || hashParams.get(key) || '';

  const $ = (id) => document.getElementById(id);
  const ui = {
    pill: $('phase-pill'),
    hint: $('global-hint'),
    manual: $('stage-manual'),
    manualForm: $('manual-form'),
    shortCode: $('short-code'),
    apply: $('btn-apply'),
    manualError: $('manual-error'),
    waiting: $('stage-waiting'),
    waitingText: $('waiting-text'),
    verifyCode: $('verify-code'),
    verifyCodeValue: $('verify-code-value'),
    retry: $('btn-retry'),
    ended: $('stage-ended'),
    endedText: $('ended-text'),
    reconnect: $('btn-reconnect'),
    connected: $('stage-connected'),
    tvInfo: $('tv-info'),
    remaining: $('remaining'),
    connectedHint: $('connected-hint'),
    importForm: $('import-form'),
    importCard: $('import-card'),
    emptyTvBanner: $('empty-tv-banner'),
    searchCard: $('search-card'),
    importUrl: $('import-url'),
    importButton: $('btn-import'),
    importCancel: $('btn-import-cancel'),
    importStatus: $('import-status'),
    searchForm: $('search-form'),
    searchInput: $('search-input'),
    searchButton: $('btn-search'),
    searchStatus: $('search-status'),
    playPause: $('btn-playpause'),
    remoteStatus: $('remote-status'),
    toast: $('toast'),
  };

  const model = {
    phase: 'off',
    sessionId: '',
    secret: '',
    pendingToken: '',
    sessionToken: '',
    verifyCode: '',
    tvName: '',
    phoneLabel: '',
    canControl: false,
    awaitingConfirm: false,
    remainingMs: 0,
    expiresAtMs: 0,
    localRemainingMs: 0,
    paused: false,
    message: '',
    hasSubscription: null,
  };

  const latestByElement = new WeakMap();

  let pollTimer = null;
  let countdownTimer = null;
  let applying = false;
  let importAbort = null;
  let importPending = false;
  let searchPending = false;
  let lastSearchKey = '';
  let lastSearchAt = 0;
  let composing = false;
  let longPress = null;
  let toastTimer = null;

  const pendingActions = new Set();

  function newRequestId() {
    if (window.crypto && typeof window.crypto.randomUUID === 'function') {
      return window.crypto.randomUUID();
    }
    return `req-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`;
  }

  function phaseLabel(phase) {
    switch (phase) {
      case 'connected': return '已连接';
      case 'waitingConfirm': return '等待电视确认';
      case 'waitingScan': return '等待扫码';
      case 'ended': return '已结束';
      case 'expired': return '已过期';
      default: return '未连接';
    }
  }

  function setPill(phase) {
    ui.pill.textContent = phaseLabel(phase);
    ui.pill.dataset.phase = phase;
  }

  function showToast(text, kind = '') {
    if (!text) return;
    ui.toast.textContent = text;
    ui.toast.dataset.kind = kind;
    ui.toast.classList.remove('hidden');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => ui.toast.classList.add('hidden'), 3200);
  }

  function setStatus(element, text, kind = '') {
    element.textContent = text || '';
    element.dataset.kind = kind;
  }

  function showOnly(section) {
    for (const node of [ui.manual, ui.waiting, ui.ended, ui.connected]) {
      node.classList.toggle('hidden', node !== section);
    }
  }

  function setManualError(text) {
    ui.manualError.textContent = text || '';
  }

  function applyPhaseView() {
    setPill(model.phase);
    const showVerify =
      (model.phase === 'waitingConfirm' || model.phase === 'waitingScan') &&
      Boolean(model.verifyCode);
    ui.verifyCode.classList.toggle('hidden', !showVerify);
    if (showVerify) ui.verifyCodeValue.textContent = model.verifyCode;
    ui.tvInfo.textContent = model.tvName
      ? `已连接 ${model.tvName}`
      : '已连接电视';
    ui.connectedHint.textContent = model.canControl
      ? '可以在手机上搜索、选片和遥控；导入需在电视上确认。'
      : '电视尚未确认连接，暂时不能操作。';
    ui.importButton.disabled = !model.canControl || importPending;
    ui.searchButton.disabled = !model.canControl;
    ui.playPause.disabled = !model.canControl;
    for (const button of document.querySelectorAll('[data-action]')) {
      button.disabled = !model.canControl;
    }
    updateRemainingText();
    switch (model.phase) {
      case 'connected':
        showOnly(ui.connected);
        stopPolling();
        break;
      case 'waitingConfirm':
      case 'waitingScan':
        ui.waitingText.textContent = model.awaitingConfirm
          ? '申请已送到电视。请在电视上核对来源并允许连接。'
          : '正在连接电视…';
        showOnly(ui.waiting);
        startPolling();
        break;
      case 'ended':
      case 'expired':
        ui.endedText.textContent = model.message ||
          (model.phase === 'expired'
            ? '本次配对已过期，请重新扫码或输入电视上的新短码。'
            : '连接已结束，旧页面不能继续操作电视。');
        showOnly(ui.ended);
        stopPolling();
        stopCountdown();
        break;
      default:
        showOnly(ui.manual);
        stopPolling();
        stopCountdown();
    }
    updatePlayPauseLabel();
    applyContentEmphasis();
  }

  function applyContentEmphasis() {
    const has = model.hasSubscription;
    ui.importCard.classList.toggle('emphasis', has === false);
    ui.emptyTvBanner.classList.toggle('hidden', has !== false);
    ui.searchCard.classList.toggle('emphasis', has === true);
  }

  function hydrateState(raw) {
    if (!raw || typeof raw !== 'object') return false;
    const next = String(raw.phase || 'off');
    model.phase = next;
    model.sessionId = String(raw.sessionId || model.sessionId || '');
    model.tvName = String(raw.tvName || model.tvName || '');
    model.phoneLabel = String(raw.phoneLabel || model.phoneLabel || '');
    model.canControl = raw.canControl === true && next === 'connected';
    model.awaitingConfirm = raw.awaitingConfirm === true ||
      next === 'waitingConfirm';
    model.remainingMs = Number(raw.remainingMs) || 0;
    model.expiresAtMs = Number(raw.expiresAtMs) || 0;
    model.localRemainingMs = model.remainingMs;
    model.message = String(raw.message || '');
    if (typeof raw.sessionToken === 'string' && raw.sessionToken) {
      model.sessionToken = raw.sessionToken;
    }
    if (raw.payload && typeof raw.payload.pendingToken === 'string') {
      model.pendingToken = raw.payload.pendingToken;
    }
    if (raw.payload && raw.payload.verifyCode) {
      model.verifyCode = String(raw.payload.verifyCode);
    }
    if (raw.pending && raw.pending.verifyCode) {
      model.verifyCode = String(raw.pending.verifyCode);
    }
    if (typeof raw.paused === 'boolean') model.paused = raw.paused;
    if (typeof raw.hasSubscription === 'boolean') {
      model.hasSubscription = raw.hasSubscription;
    } else if (typeof raw.hasSites === 'boolean') {
      model.hasSubscription = raw.hasSites;
    }
    applyPhaseView();
    if (model.phase === 'waitingConfirm' || model.phase === 'waitingScan') {
      startCountdown();
    } else if (model.phase === 'connected') {
      startCountdown();
    } else {
      stopCountdown();
    }
    return true;
  }

  function updateRemainingText() {
    if (model.phase === 'connected' ||
        model.phase === 'waitingConfirm' ||
        model.phase === 'waitingScan') {
      const total = Math.max(0, Math.ceil(model.localRemainingMs / 1000));
      const minutes = String(Math.floor(total / 60)).padStart(2, '0');
      const seconds = String(total % 60).padStart(2, '0');
      ui.remaining.textContent = `剩余 ${minutes}:${seconds}`;
    } else {
      ui.remaining.textContent = '';
    }
  }

  function startCountdown() {
    stopCountdown();
    if (!model.expiresAtMs && model.localRemainingMs <= 0) return;
    const endAt = model.expiresAtMs || (Date.now() + model.localRemainingMs);
    countdownTimer = setInterval(() => {
      model.localRemainingMs = Math.max(0, endAt - Date.now());
      updateRemainingText();
      if (model.localRemainingMs <= 0) {
        model.canControl = false;
        model.phase = 'expired';
        model.message = '连接已过期，请重新扫码或输入电视上的新短码。';
        applyPhaseView();
      }
    }, 1000);
  }

  function stopCountdown() {
    if (countdownTimer) {
      clearInterval(countdownTimer);
      countdownTimer = null;
    }
  }

  function startPolling() {
    if (pollTimer || preview) return;
    pollTimer = setInterval(async () => {
      try {
        const body = await fetchState();
        if (body) handleStateFromResponse(body);
      } catch (_) {
        stopPolling();
        showToast('与电视的连接中断，请重新扫码。', 'error');
        model.canControl = false;
      }
    }, 1200);
  }

  function stopPolling() {
    if (pollTimer) {
      clearInterval(pollTimer);
      pollTimer = null;
    }
  }

  async function fetchState() {
    const headers = { Accept: 'application/json' };
    if (model.sessionToken) {
      headers['X-Misa-Session'] = model.sessionToken;
    } else if (model.pendingToken) {
      headers['X-Misa-Pending'] = model.pendingToken;
    }
    const response = await fetch(ENDPOINTS.state, {
      method: 'GET',
      cache: 'no-store',
      headers,
    });
    if (!response.ok) throw new Error(`state ${response.status}`);
    return response.json();
  }

  async function postJson(path, body, options = {}) {
    const headers = {
      'Content-Type': 'application/json',
      Accept: 'application/json',
      ...(options.headers || {}),
    };
    if (model.sessionToken) headers['X-Misa-Session'] = model.sessionToken;
    const response = await fetch(path, {
      method: 'POST',
      cache: 'no-store',
      credentials: 'same-origin',
      headers,
      body: JSON.stringify(body),
      signal: options.signal,
    });
    let data = null;
    try {
      data = await response.json();
    } catch (_) {
      data = null;
    }
    if (!response.ok && !data) throw new Error(`http ${response.status}`);
    return data || {};
  }

  function reasonText(reason) {
    switch (reason) {
      case 'unauthorized': return '电视尚未确认连接或连接已结束';
      case 'expired': return '本次连接已过期，请重新扫码';
      case 'waitingConfirm': return '电视还在等待确认';
      case 'targetUnavailable': return '电视当前页面不接受这个操作';
      case 'busy': return '电视正在处理上一条操作，请稍后再试';
      case 'invalidParams': return '输入内容不合法';
      case 'unsupported': return '电视不支持这个操作';
      default: return '电视没有执行这个操作';
    }
  }

  function handleStateFromResponse(data) {
    if (!data) return;
    if (typeof data.sessionToken === 'string' && data.sessionToken) {
      model.sessionToken = data.sessionToken;
    }
    if (data.payload && typeof data.payload.pendingToken === 'string') {
      model.pendingToken = data.payload.pendingToken;
    }
    if (data.payload && data.payload.verifyCode) {
      model.verifyCode = String(data.payload.verifyCode);
    }
    if (data.pending && data.pending.verifyCode) {
      model.verifyCode = String(data.pending.verifyCode);
    }
    if (data.state && typeof data.state === 'object') {
      hydrateState(data.state);
    } else if (data.phase) {
      hydrateState(data);
    }
  }

  async function applyPairing({ sessionId, secret, shortCode }) {
    if (applying) return;
    applying = true;
    ui.apply.disabled = true;
    setManualError('');
    try {
      if (preview) {
        model.phase = 'connected';
        model.canControl = true;
        model.tvName = '示例电视';
        model.remainingMs = 540000;
        applyPhaseView();
        return;
      }
      const body = {
        protocolVersion: PROTOCOL,
        requestId: newRequestId(),
        sessionId: sessionId || '',
        secret: secret || '',
        shortCode: shortCode || '',
        phoneLabel: '手机浏览器',
        clientTimeMs: Date.now(),
      };
      const data = await postJson(ENDPOINTS.apply, body);
      if (data.payload && typeof data.payload.pendingToken === 'string') {
        model.pendingToken = data.payload.pendingToken;
      }
      if (data.payload && data.payload.verifyCode) {
        model.verifyCode = String(data.payload.verifyCode);
      }
      if (data.payload && data.payload.phoneLabel) {
        model.phoneLabel = String(data.payload.phoneLabel);
      }
      if (typeof data.sessionToken === 'string') {
        model.sessionToken = data.sessionToken;
      }
      if (data.ok === false) {
        const text = data.message || reasonText(data.reason);
        setManualError(text);
        showToast(text, 'error');
        const phase = data.state && data.state.phase;
        if (phase === 'ended' || phase === 'expired') {
          handleStateFromResponse(data);
        }
        return;
      }
      handleStateFromResponse(data);
      if (model.phase === 'off' || model.phase === 'waitingScan') {
        model.phase = 'waitingConfirm';
        model.awaitingConfirm = true;
        applyPhaseView();
      }
      if (model.phase === 'connected') {
        model.canControl = true;
        applyPhaseView();
      }
    } catch (_) {
      setManualError('无法连接电视，请确认手机与电视在同一网络后重试。');
      showToast('连接电视失败', 'error');
    } finally {
      applying = false;
      ui.apply.disabled = false;
    }
  }

  function mapImportError(url) {
    if (!url) return '请输入订阅地址';
    if (url.length > MAX_URL) return `订阅地址不能超过 ${MAX_URL} 个字符`;
    let parsed = null;
    try {
      parsed = new URL(url);
    } catch (_) {
      return '订阅地址格式不正确';
    }
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      return '只支持 http 或 https 订阅地址';
    }
    if (parsed.username || parsed.password) {
      return '地址里含账号或密码，请改用电视本机导入';
    }
    return '';
  }

  async function submitImport(event) {
    event.preventDefault();
    if (!model.canControl || importPending) return;
    const url = ui.importUrl.value.trim();
    const error = mapImportError(url);
    if (error) {
      setStatus(ui.importStatus, error, 'error');
      return;
    }
    importPending = true;
    ui.importButton.disabled = true;
    ui.importCancel.classList.remove('hidden');
    setStatus(ui.importStatus, '正在发送给电视…');
    importAbort = new AbortController();
    try {
      const response = await sendAction(
        'submitImport',
        { url },
        { signal: importAbort.signal, statusElement: ui.importStatus },
      );
      if (response && response.__stale) return;
      if (response && response.ok) {
        setStatus(ui.importStatus, '已交给电视预览，请在电视上确认后才会保存。', 'ok');
        ui.importUrl.value = '';
        showToast('已交给电视预览');
      } else if (response) {
        setStatus(
          ui.importStatus,
          response.message || reasonText(response.reason),
          'error',
        );
      }
    } catch (error) {
      if (error && error.name === 'AbortError') {
        setStatus(ui.importStatus, '已取消等待结果；电视可能仍在预览。');
      } else {
        setStatus(ui.importStatus, '发送失败，请确认连接后重试。', 'error');
      }
    } finally {
      importPending = false;
      importAbort = null;
      ui.importButton.disabled = !model.canControl;
      ui.importCancel.classList.add('hidden');
    }
  }

  function cancelImport() {
    if (importAbort) {
      importAbort.abort();
      importAbort = null;
    }
  }

  async function submitSearch(event) {
    event.preventDefault();
    if (event && event.isComposing) return;
    if (composing || !model.canControl || searchPending) return;
    const query = ui.searchInput.value.trim();
    if (!query) {
      setStatus(ui.searchStatus, '请输入片名', 'error');
      return;
    }
    if (query.length > MAX_SEARCH) {
      setStatus(ui.searchStatus, `片名不能超过 ${MAX_SEARCH} 个字符`, 'error');
      return;
    }
    const dedupeKey = `search|${query}`;
    const now = Date.now();
    if (dedupeKey === lastSearchKey && now - lastSearchAt < 800) return;
    lastSearchKey = dedupeKey;
    lastSearchAt = now;
    searchPending = true;
    ui.searchButton.disabled = true;
    setStatus(ui.searchStatus, '已发送搜索，等待电视执行…');
    try {
      const response = await sendAction(
        'search',
        { query },
        { statusElement: ui.searchStatus },
      );
      if (response && response.__stale) return;
      if (response && response.ok) {
        setStatus(ui.searchStatus, '已发送到电视；结果请看电视画面。', 'ok');
      } else if (response) {
        setStatus(
          ui.searchStatus,
          response.message || reasonText(response.reason),
          'error',
        );
      }
    } catch (_) {
      setStatus(ui.searchStatus, '搜索发送失败，请检查连接。', 'error');
    } finally {
      searchPending = false;
      ui.searchButton.disabled = !model.canControl;
    }
  }

  async function sendAction(action, actionParams = {}, options = {}) {
    if (!model.canControl || model.phase !== 'connected') {
      return {
        ok: false,
        reason: 'unauthorized',
        message: '电视尚未确认连接或连接已结束',
      };
    }
    const requestId = newRequestId();
    const dedupeKey = options.dedupeKey || '';
    if (dedupeKey) {
      if (pendingActions.has(dedupeKey)) return null;
      pendingActions.add(dedupeKey);
    }
    const body = {
      protocolVersion: PROTOCOL,
      requestId,
      sessionId: model.sessionId,
      action,
      params: actionParams,
      clientTimeMs: Date.now(),
    };
    if (options.statusElement) {
      latestByElement.set(options.statusElement, requestId);
    }
    try {
      const data = await postJson(ENDPOINTS.action, body, options.signal);
      const stale =
        Boolean(options.statusElement) &&
        latestByElement.get(options.statusElement) !== requestId;
      if (!stale) {
        handleStateFromResponse(data);
        if (data.state === undefined && data.phase) {
          handleStateFromResponse(data);
        }
      }
      return Object.assign({}, data, { __stale: stale });
    } finally {
      if (dedupeKey) pendingActions.delete(dedupeKey);
    }
  }

  function updatePlayPauseLabel() {
    ui.playPause.textContent = model.paused ? '继续' : '暂停';
    ui.playPause.setAttribute(
      'aria-label',
      model.paused ? '继续播放' : '暂停播放',
    );
  }

  async function togglePlayPause() {
    if (!model.canControl) return;
    const action = model.paused ? 'resume' : 'pause';
    try {
      const response = await sendAction(action, {}, { statusElement: ui.remoteStatus });
      if (response && response.__stale) return;
      if (response && response.ok) {
        const payloadPaused =
          response.payload && typeof response.payload.paused === 'boolean'
            ? response.payload.paused
            : null;
        model.paused = payloadPaused === null ? action === 'pause' : payloadPaused;
        updatePlayPauseLabel();
        setStatus(ui.remoteStatus, action === 'pause' ? '已暂停' : '已继续', 'ok');
      } else if (response) {
        setStatus(
          ui.remoteStatus,
          response.message || reasonText(response.reason),
          'error',
        );
      }
    } catch (_) {
      setStatus(ui.remoteStatus, '暂停/继续发送失败，请检查连接。', 'error');
    }
  }

  async function sendRemoteAction(action, actionParams = {}) {
    if (!model.canControl) return;
    try {
      const response = await sendAction(action, actionParams, {
        statusElement: ui.remoteStatus,
      });
      if (response && response.ok === false) {
        setStatus(
          ui.remoteStatus,
          response.message || reasonText(response.reason),
          'error',
        );
      }
    } catch (_) {
      stopLongPress();
      setStatus(ui.remoteStatus, '遥控发送失败，请检查连接。', 'error');
    }
  }

  function startLongPress(button) {
    stopLongPress();
    const direction = button.dataset.direction;
    if (!direction) return;
    let repeats = 0;
    const tick = () => {
      if (!model.canControl) {
        stopLongPress();
        return;
      }
      sendRemoteAction('direction', { direction });
      repeats += 1;
      if (repeats >= 40) stopLongPress();
    };
    tick();
    longPress = {
      timer: setInterval(tick, 220),
      button,
    };
  }

  function stopLongPress() {
    if (!longPress) return;
    clearInterval(longPress.timer);
    longPress = null;
  }

  function bindRemote() {
    for (const button of document.querySelectorAll('[data-action]')) {
      const action = button.dataset.action;
      if (action === 'pause' || action === 'resume') {
        button.addEventListener('click', (event) => {
          event.preventDefault();
          togglePlayPause();
        });
        continue;
      }
      if (action === 'direction') {
        button.addEventListener('pointerdown', (event) => {
          event.preventDefault();
          startLongPress(button);
        });
        for (const type of ['pointerup', 'pointercancel', 'pointerleave', 'lostpointercapture']) {
          button.addEventListener(type, stopLongPress);
        }
        button.addEventListener('click', (event) => event.preventDefault());
        continue;
      }
      button.addEventListener('click', (event) => {
        event.preventDefault();
        if (action === 'nextEpisode' || action === 'previousEpisode') {
          sendRemoteAction(action).then(() => {
            if (model.canControl) setStatus(ui.remoteStatus, '已发送切集', 'ok');
          });
        } else {
          sendRemoteAction(action);
        }
      });
    }
    window.addEventListener('blur', stopLongPress);
    document.addEventListener('visibilitychange', () => {
      if (document.hidden) stopLongPress();
    });
  }

  function stripPairingFromAddress() {
    if (!window.history || !window.history.replaceState) return;
    const clean = window.location.pathname + (preview ? '?preview=1' : '');
    window.history.replaceState(null, document.title, clean);
  }

  function setupPreview() {
    const stage = params.get('stage') || 'connected';
    const code = params.get('code') || '482913';
    ui.shortCode.value = code;
    model.sessionId = 'sess-preview';
    model.tvName = '示例电视';
    model.phoneLabel = '示例手机';
    model.remainingMs = 540000;
    model.localRemainingMs = 540000;
    const hasSubscription = params.get('hasSubscription');
    if (hasSubscription === '0') model.hasSubscription = false;
    if (hasSubscription === '1') model.hasSubscription = true;
    if (stage === 'waiting') {
      model.phase = 'waitingConfirm';
      model.awaitingConfirm = true;
      showOnly(ui.waiting);
      setPill('waitingConfirm');
    } else if (stage === 'ended' || stage === 'rejected') {
      model.phase = 'ended';
      model.message = stage === 'rejected'
        ? '电视拒绝了连接请求，请确认后重新扫码。'
        : '连接已结束，旧页面不能继续操作电视。';
      showOnly(ui.ended);
      ui.endedText.textContent = model.message;
      setPill('ended');
    } else if (stage === 'expired') {
      model.phase = 'expired';
      model.message = '本次配对已过期，请重新扫码或输入电视上的新短码。';
      showOnly(ui.ended);
      ui.endedText.textContent = model.message;
      setPill('expired');
    } else if (stage === 'manual') {
      model.phase = 'off';
      showOnly(ui.manual);
      setPill('off');
    } else if (stage === 'empty') {
      model.phase = 'connected';
      model.canControl = true;
      model.hasSubscription = false;
      applyPhaseView();
    } else {
      model.phase = 'connected';
      model.canControl = true;
      applyPhaseView();
    }
    bindPreviewActions();
  }

  function bindPreviewActions() {
    ui.apply.disabled = false;
    ui.manualForm.addEventListener('submit', (event) => {
      event.preventDefault();
      model.phase = 'waitingConfirm';
      model.awaitingConfirm = true;
      applyPhaseView();
    });
    ui.retry.addEventListener('click', () => {
      model.phase = 'manual';
      applyPhaseView();
    });
    ui.reconnect.addEventListener('click', () => {
      window.location.href = window.location.pathname + '?preview=1&stage=manual';
    });
    ui.importForm.addEventListener('submit', (event) => {
      event.preventDefault();
      const url = ui.importUrl.value.trim();
      const error = mapImportError(url);
      if (error) {
        setStatus(ui.importStatus, error, 'error');
        return;
      }
      setStatus(ui.importStatus, '已交给电视预览，请在电视上确认后才会保存。', 'ok');
      ui.importUrl.value = '';
    });
    ui.searchForm.addEventListener('submit', (event) => {
      event.preventDefault();
      if (event.isComposing || composing) return;
      const query = ui.searchInput.value.trim();
      if (!query) return;
      setStatus(ui.searchStatus, '已发送到电视；结果请看电视画面。', 'ok');
    });
    bindRemote();
    setStatus(ui.remoteStatus, '演示模式：不会连接任何服务。');
  }

  function bindRealPage() {
    ui.manualForm.addEventListener('submit', async (event) => {
      event.preventDefault();
      const code = ui.shortCode.value.trim();
      if (!/^\d{4,8}$/.test(code)) {
        setManualError('请输入电视上显示的短码');
        return;
      }
      await applyPairing({ sessionId: '', secret: '', shortCode: code });
    });
    ui.retry.addEventListener('click', () => {
      window.location.href = window.location.pathname;
    });
    ui.reconnect.addEventListener('click', () => {
      window.location.href = window.location.pathname;
    });
    ui.importForm.addEventListener('submit', submitImport);
    ui.importCancel.addEventListener('click', cancelImport);
    ui.searchForm.addEventListener('submit', submitSearch);
    ui.searchInput.addEventListener('compositionstart', () => {
      composing = true;
    });
    ui.searchInput.addEventListener('compositionend', () => {
      composing = false;
    });
    ui.searchInput.addEventListener('keydown', (event) => {
      if (event.key !== 'Enter') return;
      if (event.isComposing || composing) event.preventDefault();
    });
    bindRemote();
  }

  async function boot() {
    const sessionId = pairingValue('session');
    const secret = pairingValue('secret');
    const shortCode =
      pairingValue('code') || pairingValue('shortCode') || '';
    if (sessionId || secret) stripPairingFromAddress();

    if (preview) {
      setupPreview();
      return;
    }
    bindRealPage();
    if (sessionId || secret || shortCode) {
      await applyPairing({ sessionId, secret, shortCode });
      return;
    }
    try {
      const state = await fetchState();
      if (state && state.phase === 'connected') {
        setManualError('电视已有手机连接，请先在电视上结束旧连接，再扫码或输入短码。');
        showOnly(ui.manual);
        setPill('off');
        return;
      }
      if (state && (state.phase === 'waitingConfirm' || state.phase === 'waitingScan')) {
        setManualError('配对申请需要重新发起，请扫码或输入电视上的短码。');
        showOnly(ui.manual);
        setPill('off');
        return;
      }
    } catch (_) {
      // 没有会话或服务未启动：退回手输短码，不显示技术错误。
    }
    showOnly(ui.manual);
    setPill('off');
  }

  window.addEventListener('pageshow', (event) => {
    // 浏览器从缓存恢复时只恢复展示，不自动重放任何动作。
    if (event.persisted) {
      stopLongPress();
      stopPolling();
    }
  });

  boot();
})();
