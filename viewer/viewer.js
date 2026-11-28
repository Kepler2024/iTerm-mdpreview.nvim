import * as pdfjsLib from "./vendor/pdfjs/pdf.min.mjs";

pdfjsLib.GlobalWorkerOptions.workerSrc = "static/vendor/pdfjs/pdf.worker.min.mjs";

const RESIZE_DEBOUNCE_MS = 150;
const INTERSECTION_MARGIN = "800px 0px";
const MAX_CONCURRENT_RENDERS = 2;
const MAX_CACHED_CANVASES = 16;
const MAX_CANVAS_PIXELS = 16_777_216;
const MAX_PRERENDER_PAGES = 4;
const DISCONNECT_TIMEOUT_MS = 8000;
const SYNC_MARKER_DURATION_MS = 1550;

const pagesEl = document.getElementById("pages");
const statusPillEl = document.getElementById("status-pill");
const errorBannerEl = document.getElementById("error-banner");
const errorMessageEl = document.getElementById("error-message");
const stoppedOverlayEl = document.getElementById("stopped-overlay");

let currentSession = null;
let activeLoad = null;
let loadSeq = 0;
let syncSeq = 0;
let pendingSync = null;
let observer = null;
let eventSource = null;
let disconnectTimer = null;
let resizeTimer = null;
let activeSyncMarker = null;
let syncMarkerTimer = null;
let stopped = false;

function parseJson(raw) {
  if (!raw) return null;
  try {
    return JSON.parse(raw);
  } catch {
    return null;
  }
}

function getAvailableWidth() {
  const style = getComputedStyle(pagesEl);
  const padX = (parseFloat(style.paddingLeft) || 0) + (parseFloat(style.paddingRight) || 0);
  const clientW = document.documentElement.clientWidth || window.innerWidth;
  return Math.max(120, Math.floor(clientW - padX));
}

function getPageGap() {
  const style = getComputedStyle(pagesEl);
  return parseFloat(style.rowGap) || parseFloat(style.gap) || 12;
}

function getPageDocTop(el) {
  return el.getBoundingClientRect().top + window.scrollY;
}

function applySlotSize(slot, layoutWidth) {
  slot.scale = layoutWidth / slot.baseWidth;
  slot.cssWidth = layoutWidth;
  slot.cssHeight = slot.baseHeight * slot.scale;
  slot.el.style.width = `${slot.cssWidth}px`;
  slot.el.style.height = `${slot.cssHeight}px`;
}

function createSession(doc, loadingTask, version, firstPage, layoutWidth) {
  const vp1 = firstPage.getViewport({ scale: 1 });
  const defaultBaseW = vp1.width;
  const defaultBaseH = vp1.height;
  const pages = new Array(doc.numPages);

  for (let i = 0; i < doc.numPages; i++) {
    const pageNum = i + 1;
    const el = document.createElement("div");
    el.className = "page";
    el.dataset.page = String(pageNum);

    const slot = {
      pageNum,
      el,
      baseWidth: defaultBaseW,
      baseHeight: defaultBaseH,
      metricsKnown: pageNum === 1,
      scale: 1,
      cssWidth: 0,
      cssHeight: 0,
      canvas: null,
      renderedGen: -1,
      failedGen: -1,
      renderTask: null,
      renderingGen: -1,
    };
    applySlotSize(slot, layoutWidth);
    pages[i] = slot;
  }

  const pagePromises = new Map();
  pagePromises.set(1, Promise.resolve(firstPage));

  return {
    doc,
    loadingTask,
    version,
    numPages: doc.numPages,
    layoutWidth,
    dpr: window.devicePixelRatio || 1,
    renderGen: 1,
    defaultBaseW,
    defaultBaseH,
    pages,
    pagePromises,
    visiblePages: new Set(),
    renderedLRU: new Map(),
    activeRenders: 0,
    destroyed: false,
  };
}

function destroySession(session) {
  if (!session || session.destroyed) return;
  session.destroyed = true;

  for (const slot of session.pages) {
    if (slot.renderTask) {
      try {
        slot.renderTask.cancel();
      } catch {
        // Ignore cancellation errors during teardown.
      }
      slot.renderTask = null;
    }
    if (slot.canvas) {
      slot.canvas.width = 0;
      slot.canvas.height = 0;
      slot.canvas.remove();
      slot.canvas = null;
    }
  }

  session.visiblePages.clear();
  session.renderedLRU.clear();
  session.pagePromises.clear();
  const task = session.loadingTask || session.doc?.loadingTask;
  if (task && typeof task.destroy === "function") {
    task.destroy().catch(() => {});
  }
}

function getPdfPage(session, pageNum) {
  let promise = session.pagePromises.get(pageNum);
  if (!promise) {
    promise = session.doc.getPage(pageNum).catch((err) => {
      if (!session.destroyed) {
        session.pagePromises.delete(pageNum);
      }
      throw err;
    });
    session.pagePromises.set(pageNum, promise);
  }
  return promise;
}

async function ensureSlotMetrics(session, slot, adjustScroll) {
  const pdfPage = await getPdfPage(session, slot.pageNum);
  if (session.destroyed) return null;

  if (!slot.metricsKnown) {
    const vp1 = pdfPage.getViewport({ scale: 1 });
    slot.metricsKnown = true;
    if (Math.abs(vp1.width - slot.baseWidth) > 0.5 || Math.abs(vp1.height - slot.baseHeight) > 0.5) {
      const oldHeight = slot.cssHeight;
      const wasAboveViewport =
        adjustScroll && slot.el.isConnected && slot.el.getBoundingClientRect().bottom < 0;
      slot.baseWidth = vp1.width;
      slot.baseHeight = vp1.height;
      applySlotSize(slot, session.layoutWidth);
      if (wasAboveViewport) {
        window.scrollBy(0, slot.cssHeight - oldHeight);
      }
    }
  }

  return pdfPage;
}

function touchLRU(session, slot) {
  session.renderedLRU.delete(slot.pageNum);
  session.renderedLRU.set(slot.pageNum, slot);
}

function evictLRU(session) {
  if (session.renderedLRU.size <= MAX_CACHED_CANVASES) return;
  for (const [pageNum, slot] of session.renderedLRU) {
    if (session.renderedLRU.size <= MAX_CACHED_CANVASES) break;
    if (session.visiblePages.has(pageNum)) continue;
    if (slot.canvas) {
      slot.canvas.width = 0;
      slot.canvas.height = 0;
      slot.canvas.remove();
      slot.canvas = null;
    }
    slot.renderedGen = -1;
    session.renderedLRU.delete(pageNum);
  }
}

async function renderSlotToCanvas(session, slot, gen) {
  slot.renderingGen = gen;
  let task = null;

  try {
    let pdfPage;
    try {
      pdfPage = await ensureSlotMetrics(session, slot, session === currentSession);
    } catch (err) {
      if (!session.destroyed) {
        slot.failedGen = gen;
        console.error(`Failed to load page ${slot.pageNum}:`, err);
      }
      return false;
    }

    if (!pdfPage || session.destroyed || gen !== session.renderGen) {
      return false;
    }

    if (session === currentSession && !session.visiblePages.has(slot.pageNum)) {
      return false;
    }

    const cssViewport = pdfPage.getViewport({ scale: slot.scale });
    let effectiveDpr = Math.min(window.devicePixelRatio || 1, 3);
    const rawPixels = cssViewport.width * effectiveDpr * cssViewport.height * effectiveDpr;
    if (rawPixels > MAX_CANVAS_PIXELS) {
      effectiveDpr = Math.sqrt(MAX_CANVAS_PIXELS / (cssViewport.width * cssViewport.height));
    }

    const canvas = document.createElement("canvas");
    canvas.width = Math.max(1, Math.floor(cssViewport.width * effectiveDpr));
    canvas.height = Math.max(1, Math.floor(cssViewport.height * effectiveDpr));
    const transform = effectiveDpr !== 1 ? [effectiveDpr, 0, 0, effectiveDpr, 0, 0] : null;

    if (slot.renderTask) {
      try {
        slot.renderTask.cancel();
      } catch {
        // Ignore cancellation errors on stale task.
      }
    }

    task = pdfPage.render({ canvas, viewport: cssViewport, transform });
    slot.renderTask = task;

    try {
      await task.promise;
    } catch (err) {
      canvas.width = 0;
      canvas.height = 0;
      if (err?.name !== "RenderingCancelledException" && !session.destroyed) {
        slot.failedGen = gen;
        console.error(`Failed to render page ${slot.pageNum}:`, err);
      }
      return false;
    }

    if (session.destroyed || gen !== session.renderGen) {
      canvas.width = 0;
      canvas.height = 0;
      return false;
    }

    if (slot.canvas) {
      const oldCanvas = slot.canvas;
      oldCanvas.replaceWith(canvas);
      oldCanvas.width = 0;
      oldCanvas.height = 0;
    } else {
      slot.el.prepend(canvas);
    }

    slot.canvas = canvas;
    slot.renderedGen = gen;
    slot.failedGen = -1;
    touchLRU(session, slot);
    if (session === currentSession) {
      evictLRU(session);
    }
    return true;
  } finally {
    if (task && slot.renderTask === task) {
      slot.renderTask = null;
    }
    if (slot.renderingGen === gen) {
      slot.renderingGen = -1;
    }
  }
}

function findPageIndexAtDocY(session, docY) {
  const pages = session.pages;
  let lo = 0;
  let hi = pages.length - 1;
  let best = 0;

  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    const top = getPageDocTop(pages[mid].el);
    if (top <= docY) {
      best = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }

  return best;
}

function captureScrollAnchor(session) {
  if (!session || session.pages.length === 0) return null;
  const scrollY = window.scrollY;
  if (scrollY <= 1) {
    return { pageIndex: 1, fraction: 0, atTop: true };
  }

  const idx = findPageIndexAtDocY(session, scrollY);
  const slot = session.pages[idx];
  const top = getPageDocTop(slot.el);
  const height = slot.el.getBoundingClientRect().height || slot.cssHeight || 1;
  const fraction = (scrollY - top) / height;

  return {
    pageIndex: slot.pageNum,
    fraction: Math.max(-0.25, Math.min(1.25, fraction)),
    atTop: false,
  };
}

function restoreScrollAnchor(session, anchor) {
  if (!session || !anchor || session.pages.length === 0) return;
  if (anchor.atTop) {
    window.scrollTo(0, 0);
    return;
  }

  const clampedPage = Math.max(1, Math.min(anchor.pageIndex, session.numPages));
  const slot = session.pages[clampedPage - 1];
  const top = getPageDocTop(slot.el);
  const height = slot.el.getBoundingClientRect().height || slot.cssHeight || 1;
  const fraction = anchor.pageIndex > session.numPages ? 0 : anchor.fraction;
  const targetY = Math.max(0, top + fraction * height);
  window.scrollTo(0, targetY);
}

function computePreRenderPages(session, anchor, syncTarget) {
  const numPages = session.numPages;
  if (numPages === 0) return [];

  if (syncTarget) {
    const p = Math.trunc(Number(syncTarget.page));
    if (Number.isInteger(p) && p >= 1 && p <= numPages) {
      const list = [p];
      if (p - 1 >= 1) list.push(p - 1);
      if (p + 1 <= numPages) list.push(p + 1);
      return list;
    }
  }

  const gap = getPageGap();
  const viewportH = window.innerHeight || 800;
  let startPage = 1;
  let offsetInPage = 0;

  if (anchor && !anchor.atTop) {
    startPage = Math.max(1, Math.min(anchor.pageIndex, numPages));
    const slot = session.pages[startPage - 1];
    offsetInPage = anchor.pageIndex > numPages ? 0 : Math.max(0, anchor.fraction) * slot.cssHeight;
  }

  const result = [];
  if (anchor && anchor.fraction < 0 && startPage > 1) {
    result.push(startPage - 1);
  }

  let coveredH = -offsetInPage;
  for (let p = startPage; p <= numPages && result.length < MAX_PRERENDER_PAGES; p++) {
    result.push(p);
    coveredH += session.pages[p - 1].cssHeight + gap;
    if (coveredH >= viewportH) break;
  }

  return result;
}

function pumpRenderQueue(session) {
  if (!session || session.destroyed || session !== currentSession) return;

  while (session.activeRenders < MAX_CONCURRENT_RENDERS) {
    const centerIdx = findPageIndexAtDocY(session, window.scrollY + window.innerHeight / 2);
    const centerPage = session.pages[centerIdx] ? session.pages[centerIdx].pageNum : 1;

    let bestSlot = null;
    let bestDist = Infinity;

    for (const pageNum of session.visiblePages) {
      const slot = session.pages[pageNum - 1];
      if (!slot) continue;
      if (slot.renderedGen === session.renderGen) continue;
      if (slot.failedGen === session.renderGen) continue;
      if (slot.renderingGen === session.renderGen) continue;
      const dist = Math.abs(pageNum - centerPage);
      if (dist < bestDist) {
        bestDist = dist;
        bestSlot = slot;
      }
    }

    if (!bestSlot) break;

    const gen = session.renderGen;
    bestSlot.renderingGen = gen;
    session.activeRenders++;
    renderSlotToCanvas(session, bestSlot, gen).finally(() => {
      session.activeRenders--;
      pumpRenderQueue(session);
    });
  }
}

function attachObserver(session) {
  if (observer) {
    observer.disconnect();
    observer = null;
  }

  observer = new IntersectionObserver(
    (entries) => {
      if (session.destroyed || session !== currentSession) return;
      let needPump = false;

      for (const entry of entries) {
        const pageNum = Number(entry.target.dataset.page);
        const slot = session.pages[pageNum - 1];
        if (!slot) continue;

        if (entry.isIntersecting) {
          session.visiblePages.add(pageNum);
          if (slot.renderedGen === session.renderGen) {
            touchLRU(session, slot);
          } else {
            needPump = true;
          }
        } else {
          session.visiblePages.delete(pageNum);
          if (slot.renderTask) {
            slot.renderTask.cancel();
          }
        }
      }

      evictLRU(session);
      if (needPump) {
        pumpRenderQueue(session);
      }
    },
    { root: null, rootMargin: INTERSECTION_MARGIN, threshold: 0 }
  );

  for (const slot of session.pages) {
    observer.observe(slot.el);
  }
}

function clearSyncMarker() {
  if (syncMarkerTimer !== null) {
    clearTimeout(syncMarkerTimer);
    syncMarkerTimer = null;
  }
  if (activeSyncMarker) {
    activeSyncMarker.remove();
    activeSyncMarker = null;
  }
}

function showSyncMarker(slot, vx, vy, maxW, maxH) {
  clearSyncMarker();
  const clampedX = Math.max(0, Math.min(maxW, vx));
  const clampedY = Math.max(0, Math.min(maxH, vy));

  const marker = document.createElement("div");
  marker.className = "sync-marker";
  marker.style.left = `${clampedX}px`;
  marker.style.top = `${clampedY}px`;
  slot.el.appendChild(marker);
  activeSyncMarker = marker;

  syncMarkerTimer = setTimeout(() => {
    if (activeSyncMarker === marker) {
      marker.remove();
      activeSyncMarker = null;
      syncMarkerTimer = null;
    }
  }, SYNC_MARKER_DURATION_MS);
}

async function performSync(session, payload) {
  if (!session || session.destroyed || session !== currentSession) return;

  const pageNum = Math.trunc(Number(payload?.page));
  const x = Number(payload?.x);
  const y = Number(payload?.y);
  if (!Number.isInteger(pageNum) || pageNum < 1 || pageNum > session.numPages) return;
  if (!Number.isFinite(x) || !Number.isFinite(y)) return;

  const mySyncSeq = ++syncSeq;
  const slot = session.pages[pageNum - 1];
  let pdfPage;
  try {
    pdfPage = await ensureSlotMetrics(session, slot, true);
  } catch (err) {
    if (!session.destroyed) {
      console.error(`Sync failed to load page ${pageNum}:`, err);
    }
    return;
  }

  if (!pdfPage || session.destroyed || session !== currentSession || mySyncSeq !== syncSeq) {
    return;
  }

  const view = pdfPage.view;
  const viewport = pdfPage.getViewport({ scale: slot.scale });
  const [vx, vy] = viewport.convertToViewportPoint(x + view[0], view[3] - y);

  const pageTop = getPageDocTop(slot.el);
  const targetY = Math.max(0, pageTop + vy - window.innerHeight / 2);
  window.scrollTo(0, targetY);

  showSyncMarker(slot, vx, vy, viewport.width, viewport.height);

  session.visiblePages.add(pageNum);
  pumpRenderQueue(session);
}

function handleSync(payload) {
  if (activeLoad !== null || !currentSession) {
    pendingSync = payload;
    return;
  }
  performSync(currentSession, payload);
}

function cancelActiveLoad() {
  if (!activeLoad) return;
  const prev = activeLoad;
  activeLoad = null;
  prev.abortController.abort();
  if (prev.session) {
    destroySession(prev.session);
  } else if (prev.loadingTask) {
    prev.loadingTask.destroy().catch(() => {});
  }
}

async function loadPdf(version) {
  const mySeq = ++loadSeq;
  cancelActiveLoad();

  const abortController = new AbortController();
  const loadState = {
    seq: mySeq,
    version,
    abortController,
    loadingTask: null,
    session: null,
  };
  activeLoad = loadState;

  try {
    const response = await fetch(`pdf?v=${encodeURIComponent(version)}`, {
      cache: "no-store",
      signal: abortController.signal,
    });
    if (!response.ok) {
      if (response.status !== 404) {
        console.error(`Failed to fetch PDF (HTTP ${response.status})`);
      }
      return;
    }

    const buffer = await response.arrayBuffer();
    if (mySeq !== loadSeq || stopped) return;

    const loadingTask = pdfjsLib.getDocument({
      data: new Uint8Array(buffer),
      wasmUrl: new URL("static/vendor/pdfjs/wasm/", document.baseURI).href,
      standardFontDataUrl: new URL("static/vendor/pdfjs/standard_fonts/", document.baseURI).href,
      cMapUrl: new URL("static/vendor/pdfjs/cmaps/", document.baseURI).href,
      cMapPacked: true,
    });
    loadState.loadingTask = loadingTask;

    const doc = await loadingTask.promise;
    if (mySeq !== loadSeq || stopped) {
      loadingTask.destroy().catch(() => {});
      return;
    }

    if (doc.numPages === 0) {
      loadingTask.destroy().catch(() => {});
      return;
    }

    const firstPage = await doc.getPage(1);
    if (mySeq !== loadSeq || stopped) {
      loadingTask.destroy().catch(() => {});
      return;
    }

    const layoutWidth = getAvailableWidth();
    const newSession = createSession(doc, loadingTask, version, firstPage, layoutWidth);
    loadState.session = newSession;

    // Pre-render the pages that will be visible after the swap so reload never flashes blank.
    const initialAnchor = captureScrollAnchor(currentSession);
    const pagesToPreRender = computePreRenderPages(newSession, initialAnchor, pendingSync);
    await Promise.all(
      pagesToPreRender.map((pageNum) =>
        renderSlotToCanvas(newSession, newSession.pages[pageNum - 1], newSession.renderGen)
      )
    );

    if (mySeq !== loadSeq || stopped || newSession.destroyed) {
      destroySession(newSession);
      return;
    }

    // Re-capture reading position immediately before the atomic swap in case the user scrolled.
    const finalAnchor = captureScrollAnchor(currentSession);
    const syncToApply = pendingSync;
    pendingSync = null;

    const oldSession = currentSession;
    currentSession = newSession;
    activeLoad = null;

    if (observer) {
      observer.disconnect();
      observer = null;
    }
    clearSyncMarker();

    const fragment = document.createDocumentFragment();
    for (const slot of newSession.pages) {
      fragment.appendChild(slot.el);
    }
    pagesEl.replaceChildren(fragment);

    const hasValidSync =
      syncToApply &&
      Number.isInteger(Math.trunc(Number(syncToApply.page))) &&
      Math.trunc(Number(syncToApply.page)) >= 1 &&
      Math.trunc(Number(syncToApply.page)) <= newSession.numPages &&
      Number.isFinite(Number(syncToApply.x)) &&
      Number.isFinite(Number(syncToApply.y));

    if (hasValidSync) {
      performSync(newSession, syncToApply);
    } else if (finalAnchor) {
      restoreScrollAnchor(newSession, finalAnchor);
    }

    destroySession(oldSession);
    attachObserver(newSession);

    // If the pane width changed while this PDF was loading, immediately schedule a re-fit.
    if (Math.abs(getAvailableWidth() - newSession.layoutWidth) >= 1) {
      scheduleResize();
    }
  } catch (err) {
    if (err?.name === "AbortError" || mySeq !== loadSeq || stopped) {
      return;
    }
    console.error("Failed to load PDF:", err);
  } finally {
    if (activeLoad === loadState) {
      activeLoad = null;
    }
  }
}

function handleResize() {
  resizeTimer = null;
  if (!currentSession || currentSession.destroyed) return;

  const newWidth = getAvailableWidth();
  const newDpr = window.devicePixelRatio || 1;
  if (Math.abs(newWidth - currentSession.layoutWidth) < 1 && newDpr === currentSession.dpr) {
    return;
  }

  const anchor = captureScrollAnchor(currentSession);
  currentSession.layoutWidth = newWidth;
  currentSession.dpr = newDpr;
  currentSession.renderGen++;

  for (const slot of currentSession.pages) {
    if (slot.renderTask) {
      try {
        slot.renderTask.cancel();
      } catch {
        // Ignore cancellation errors on resize.
      }
    }
    applySlotSize(slot, newWidth);
  }

  restoreScrollAnchor(currentSession, anchor);
  clearSyncMarker();
  pumpRenderQueue(currentSession);
}

function scheduleResize() {
  if (resizeTimer !== null) {
    clearTimeout(resizeTimer);
  }
  resizeTimer = setTimeout(handleResize, RESIZE_DEBOUNCE_MS);
}

function watchDevicePixelRatio() {
  try {
    const listen = () => {
      const dpr = window.devicePixelRatio || 1;
      const mq = window.matchMedia(`(resolution: ${dpr}dppx)`);
      if (!mq || typeof mq.addEventListener !== "function") return;
      mq.addEventListener(
        "change",
        () => {
          scheduleResize();
          listen();
        },
        { once: true }
      );
    };
    listen();
  } catch {
    // Fallback gracefully if resolution media queries are unsupported.
  }
}

async function handleDoubleClick(event) {
  if (stopped || !currentSession || currentSession.destroyed) return;
  const pageEl = event.target.closest(".page");
  if (!pageEl) return;

  const pageNum = Number(pageEl.dataset.page);
  const slot = currentSession.pages[pageNum - 1];
  if (!slot) return;

  event.preventDefault();

  const rect = pageEl.getBoundingClientRect();
  if (rect.width <= 0 || rect.height <= 0) return;

  const session = currentSession;
  let pdfPage;
  try {
    pdfPage = await getPdfPage(session, pageNum);
  } catch (err) {
    console.error(`Inverse sync failed to load page ${pageNum}:`, err);
    return;
  }

  if (session.destroyed || session !== currentSession) return;

  const view = pdfPage.view;
  const viewport = pdfPage.getViewport({ scale: slot.scale });
  const cx = (event.clientX - rect.left) * (viewport.width / rect.width);
  const cy = (event.clientY - rect.top) * (viewport.height / rect.height);
  const [px, py] = viewport.convertToPdfPoint(cx, cy);
  const x = px - view[0];
  const y = view[3] - py;

  if (!Number.isFinite(x) || !Number.isFinite(y)) return;

  fetch("inverse", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ page: pageNum, x, y }),
  }).catch(() => {});
}

function applyStatus(status, message) {
  if (status === "compiling") {
    statusPillEl.hidden = false;
  } else if (status === "error") {
    statusPillEl.hidden = true;
    errorBannerEl.hidden = false;
    if (typeof message === "string" && message.trim().length > 0) {
      errorMessageEl.textContent = message;
      errorMessageEl.hidden = false;
    } else {
      errorMessageEl.textContent = "";
      errorMessageEl.hidden = true;
    }
  } else if (status === "ok") {
    statusPillEl.hidden = true;
    errorBannerEl.hidden = true;
    errorMessageEl.textContent = "";
    errorMessageEl.hidden = true;
  }
}

function clearDisconnectTimer() {
  if (disconnectTimer !== null) {
    clearTimeout(disconnectTimer);
    disconnectTimer = null;
  }
}

function scheduleDisconnectStop() {
  if (stopped || disconnectTimer !== null) return;
  disconnectTimer = setTimeout(() => {
    disconnectTimer = null;
    if (!stopped) {
      stopPreview();
    }
  }, DISCONNECT_TIMEOUT_MS);
}

function stopPreview() {
  if (stopped) return;
  stopped = true;
  clearDisconnectTimer();
  cancelActiveLoad();
  statusPillEl.hidden = true;
  stoppedOverlayEl.hidden = false;
  if (eventSource) {
    eventSource.close();
    eventSource = null;
  }
}

function connectEvents() {
  if (stopped) return;
  eventSource = new EventSource("events");

  eventSource.addEventListener("open", () => {
    clearDisconnectTimer();
  });

  eventSource.addEventListener("hello", (event) => {
    if (stopped) return;
    clearDisconnectTimer();
    const data = parseJson(event.data);
    if (!data) return;

    applyStatus(data.status, data.message);
    const version = Number(data.version);
    if (Number.isFinite(version) && version > 0) {
      const currentVer = currentSession ? currentSession.version : 0;
      const inFlightVer = activeLoad ? activeLoad.version : 0;
      if (version !== currentVer && version !== inFlightVer) {
        loadPdf(version);
      }
    }
  });

  eventSource.addEventListener("reload", (event) => {
    if (stopped) return;
    clearDisconnectTimer();
    const data = parseJson(event.data);
    if (!data) return;

    const version = Number(data.version);
    if (!Number.isFinite(version) || version <= 0) return;

    applyStatus("ok");
    loadPdf(version);
  });

  eventSource.addEventListener("status", (event) => {
    if (stopped) return;
    clearDisconnectTimer();
    const data = parseJson(event.data);
    if (!data) return;
    applyStatus(data.status, data.message);
  });

  eventSource.addEventListener("sync", (event) => {
    if (stopped) return;
    clearDisconnectTimer();
    const data = parseJson(event.data);
    if (!data) return;
    handleSync(data);
  });

  eventSource.addEventListener("bye", () => {
    stopPreview();
  });

  eventSource.addEventListener("error", () => {
    if (stopped) return;
    if (eventSource && eventSource.readyState === EventSource.CLOSED) {
      stopPreview();
      return;
    }
    scheduleDisconnectStop();
  });
}

pagesEl.addEventListener("dblclick", handleDoubleClick);
window.addEventListener("resize", scheduleResize);
watchDevicePixelRatio();
connectEvents();
