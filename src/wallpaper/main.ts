import './styles.css';
import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { DEFAULT_CONFIG, type AuraConfig, type LyricPayload } from '../shared/types';
import { WebGLShaderBackground } from './shaderBg';
import { EqualizerVisualizer } from './visualizers';
import { CreativeLyricEngine } from './lyricCanvas';

const bgCanvas = document.getElementById('bg-canvas') as HTMLCanvasElement;
const eqCanvas = document.getElementById('eq-canvas') as HTMLCanvasElement;
const customVideo = document.getElementById('custom-video') as HTMLVideoElement;
const customImage = document.getElementById('custom-image') as HTMLImageElement;
const lyricStage = document.getElementById('lyric-stage')!;
const lyricSongEl = document.getElementById('lyric-song')!;
const lyricPrevEl = document.getElementById('lyric-prev')!;
const lyricCurrEl = document.getElementById('lyric-curr')!;
const lyricNextEl = document.getElementById('lyric-next')!;

let currentLyricText = '';
let currentLyricPrev = '';
let currentLyricSong = '';

const shaderBg = new WebGLShaderBackground(bgCanvas);
const eqCtx = eqCanvas.getContext('2d')!;
const visualizer = new EqualizerVisualizer();
const creativeLyrics = new CreativeLyricEngine();

let config: AuraConfig = { ...DEFAULT_CONFIG };

let latestBands = new Uint8Array(64);
let lastAudioAt = 0;
let lastFrameAt = performance.now();
let activeFade = 0;
let metrics = { bass: 0, mid: 0, treble: 0, beat: 0 };
let width = window.innerWidth;
let height = window.innerHeight;
let lastDpr = window.devicePixelRatio || 1;

function resize() {
  const dpr = window.devicePixelRatio || 1;
  lastDpr = dpr;
  width = window.innerWidth;
  height = window.innerHeight;
  bgCanvas.width = Math.floor(width * dpr);
  bgCanvas.height = Math.floor(height * dpr);
  eqCanvas.width = Math.floor(width * dpr);
  eqCanvas.height = Math.floor(height * dpr);
  eqCtx.setTransform(dpr, 0, 0, dpr, 0, 0);
  creativeLyrics.onResize(width, height, config.lyricStyle || 'particle');
}

window.addEventListener('resize', resize);
resize();

function applyCustomMedia(kind: string, dataUrl: string) {
  if (kind === 'video') {
    customImage.classList.add('hidden');
    customVideo.src = dataUrl;
    customVideo.classList.remove('hidden');
    customVideo.play().catch(() => {});
  } else if (kind === 'image') {
    customVideo.pause();
    customVideo.classList.add('hidden');
    customImage.src = dataUrl;
    customImage.classList.remove('hidden');
  }
}

function resolvePaletteColors(): [string, string, string] {
  const theme = config.colorTheme || 'auto';
  if (theme === 'cyber') return ['#36f1ff', '#8b7dff', '#ff4d9e'];
  if (theme === 'sunset') return ['#ffd166', '#ff7b54', '#f72585'];
  if (theme === 'emerald') return ['#34f5c5', '#06b6d4', '#3b82f6'];
  if (theme === 'ice') return ['#f8fafc', '#7dd3fc', '#818cf8'];
  switch (config.wallpaperPreset) {
    case 'blackhole':
      return ['#ffd166', '#ff7b54', '#38bdf8'];
    case 'prism':
      return ['#f472b6', '#38bdf8', '#a78bfa'];
    case 'tunnel':
      return ['#22f5e6', '#a855f7', '#ff3d8b'];
    default:
      return ['#36f1ff', '#8b7dff', '#ff4d9e'];
  }
}

function syncLyricStyleAndPalette() {
  const [c1, c2, c3] = resolvePaletteColors();
  const root = document.documentElement.style;
  root.setProperty('--c1', c1);
  root.setProperty('--c2', c2);
  root.setProperty('--c3', c3);

  const lStyle = config.lyricStyle || 'kinetic';
  lyricStage.classList.remove('style-cinema', 'style-kinetic', 'style-neon', 'style-vertical');
  lyricStage.classList.add(`style-${lStyle}`);
}

function renderCurrentLyricNode(text: string) {
  const lStyle = config.lyricStyle || 'kinetic';
  if (lStyle === 'kinetic' && text.length > 0) {
    lyricCurrEl.textContent = '';
    const chars = Array.from(text);
    const stepMs = Math.min(36, Math.max(14, Math.floor(420 / Math.max(1, chars.length))));
    chars.forEach((ch, idx) => {
      const span = document.createElement('span');
      span.className = 'kinetic-char';
      span.textContent = ch;
      span.style.animationDelay = `${idx * stepMs}ms`;
      lyricCurrEl.appendChild(span);
    });
  } else {
    lyricCurrEl.textContent = text;
    if (text.length > 0) {
      lyricCurrEl.classList.add('enter');
      requestAnimationFrame(() => {
        lyricCurrEl.classList.remove('enter');
      });
    }
  }
}

function syncMediaVisibility() {
  if (config.wallpaperPreset !== 'custom' || !config.enabled) {
    customVideo.pause();
    customVideo.classList.add('hidden');
    customImage.classList.add('hidden');
  }
  syncLyricStyleAndPalette();
  lyricStage.classList.toggle('radial-pos', config.style === 'radial' || config.style === 'orbit');
  const isCanvasLyric = creativeLyrics.isCanvasMode(config.lyricStyle || 'particle');
  const shouldShowDomLyrics =
    !isCanvasLyric && config.enabled && config.showLyrics && currentLyricText.length > 0;
  lyricStage.classList.toggle('hidden', !shouldShowDomLyrics);
}

function updateLyricDisplay(payload: LyricPayload) {
  const clean = (payload.text || '').trim();
  const prev = (payload.prev || '').trim();
  const next = (payload.next || '').trim();
  const song = (payload.song || '').trim();

  if (song) {
    currentLyricSong = song;
    lyricSongEl.textContent = song;
  }

  creativeLyrics.setLyric(clean, prev, currentLyricSong, width, height, config.lyricStyle || 'particle');

  if (clean === currentLyricText && prev === lyricPrevEl.textContent && next === lyricNextEl.textContent) {
    return;
  }

  if (payload.prev !== undefined) {
    currentLyricPrev = prev;
    lyricPrevEl.textContent = prev;
  } else if (clean.length > 0 && currentLyricText.length > 0 && clean !== currentLyricText) {
    currentLyricPrev = currentLyricText;
    lyricPrevEl.textContent = currentLyricText;
  } else if (clean.length === 0) {
    currentLyricPrev = '';
    lyricPrevEl.textContent = '';
  }

  lyricNextEl.textContent = next;
  const lineChanged = clean !== currentLyricText;
  currentLyricText = clean;

  if (lineChanged) {
    renderCurrentLyricNode(clean);
  }
  syncMediaVisibility();
}

async function initListeners() {
  try {
    config = await invoke<AuraConfig>('get_config');
    syncMediaVisibility();
  } catch {
    // preview mode
  }

  await listen<AuraConfig>('aura-config-changed', (ev) => {
    const prevLyricStyle = config.lyricStyle;
    config = ev.payload;
    syncMediaVisibility();
    if (prevLyricStyle !== config.lyricStyle && currentLyricText.length > 0) {
      creativeLyrics.setLyric(
        currentLyricText,
        currentLyricPrev,
        currentLyricSong,
        width,
        height,
        config.lyricStyle || 'particle',
      );
      renderCurrentLyricNode(currentLyricText);
    }
  });

  await listen<number[]>('aura-spectrum', (ev) => {
    const arr = ev.payload;
    const len = Math.min(64, arr.length);
    let maxVal = 0;
    for (let i = 0; i < len; i++) {
      latestBands[i] = arr[i];
      if (arr[i] > maxVal) maxVal = arr[i];
    }
    if (maxVal > 2) {
      lastAudioAt = performance.now();
    }
  });

  await listen<{ kind: string; dataUrl: string }>('aura-custom-wallpaper', (ev) => {
    applyCustomMedia(ev.payload.kind, ev.payload.dataUrl);
  });

  await listen<LyricPayload>('aura-lyric', (ev) => {
    updateLyricDisplay(ev.payload);
  });

  await listen('aura-screen-resized', () => {
    resize();
    // Re-check after macOS finishes display animation
    setTimeout(resize, 250);
  });
}

function tick(now: number) {
  const curDpr = window.devicePixelRatio || 1;
  if (window.innerWidth !== width || window.innerHeight !== height || curDpr !== lastDpr) {
    resize();
  }
  const dt = Math.min(0.05, (now - lastFrameAt) / 1000);
  lastFrameAt = now;

  if (config.enabled) {
    if (now - lastAudioAt > 260) {
      for (let i = 0; i < latestBands.length; i++) {
        latestBands[i] = Math.floor(latestBands[i] * 0.82);
      }
    }

    // Instant fade-in when audio starts, smooth fade-out after 1.8s silence
    const targetFade = now - lastAudioAt < 1800 ? 1 : 0;
    const fadeSpeed = targetFade > activeFade ? 12.0 : 1.8;
    activeFade += (targetFade - activeFade) * Math.min(1, dt * fadeSpeed);

    const tSec = now * 0.001;
    shaderBg.render(
      config.wallpaperPreset,
      tSec,
      metrics.bass,
      metrics.mid,
      metrics.treble,
      metrics.beat,
      config.bassGlow,
    );

    if (activeFade > 0.01) {
      const renderCfg = { ...config, opacity: config.opacity * activeFade };
      metrics = visualizer.render(eqCtx, width, height, latestBands, renderCfg, dt, tSec);
      const root = document.documentElement.style;
      root.setProperty('--beat', (metrics.beat * config.bassGlow).toFixed(3));
      root.setProperty('--bass', (metrics.bass * config.bassGlow).toFixed(3));
    } else {
      eqCtx.clearRect(0, 0, width, height);
      metrics = { bass: 0, mid: 0, treble: 0, beat: 0 };
      const root = document.documentElement.style;
      root.setProperty('--beat', '0');
      root.setProperty('--bass', '0');
    }

    creativeLyrics.render(
      eqCtx,
      width,
      height,
      latestBands,
      config,
      resolvePaletteColors(),
      metrics,
      dt,
      tSec,
    );
  } else {
    shaderBg.render('transparent', 0, 0, 0, 0, 0, 0);
    eqCtx.clearRect(0, 0, width, height);
  }

  requestAnimationFrame(tick);
}

initListeners();
requestAnimationFrame(tick);
