import './styles.css';
import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import {
  DEFAULT_CONFIG,
  type AuraConfig,
  type ColorTheme,
  type LyricStyle,
  type VisualizerStyle,
  type WallpaperPreset,
} from '../shared/types';

interface QqSong {
  mid: string;
  name: string;
  singer: string;
}

interface QqSongPage {
  songs: QqSong[];
  total: number;
  hasMore: boolean;
}

interface QqPlaylist {
  id: string;
  name: string;
  count: number;
  cover: string;
}

interface LrcLine {
  time: number;
  text: string;
}

type PlayMode = 'list' | 'shuffle' | 'single';

// Header & Tabs
const toggleEnabled = document.getElementById('toggle-enabled') as HTMLInputElement;
const btnClose = document.getElementById('btn-close')!;
const btnQuit = document.getElementById('btn-quit')!;
const statusText = document.getElementById('status-text')!;
const tabBar = document.getElementById('tab-bar')!;
const tabMusic = document.getElementById('tab-music')!;
const tabVisual = document.getElementById('tab-visual')!;

// Music Tab
const accountStatus = document.getElementById('account-status')!;
const btnQqLogin = document.getElementById('btn-qq-login')!;
const btnQqLogout = document.getElementById('btn-qq-logout')!;
const searchInput = document.getElementById('qq-search-input') as HTMLInputElement;
const btnRefreshPlaylists = document.getElementById('btn-refresh-playlists')!;
const playlistChips = document.getElementById('playlist-chips')!;
const listTitle = document.getElementById('list-title')!;
const listCount = document.getElementById('list-count')!;
const songListEl = document.getElementById('song-list')!;
const musicHint = document.getElementById('music-hint')!;

// Playback Deck
const npTitle = document.getElementById('np-title')!;
const npCur = document.getElementById('np-cur')!;
const npDur = document.getElementById('np-dur')!;
const npProgress = document.getElementById('np-progress')!;
const npProgressFill = document.getElementById('np-progress-fill')!;
const btnPlayMode = document.getElementById('btn-play-mode')!;
const modeIconList = document.getElementById('mode-icon-list')!;
const modeIconShuffle = document.getElementById('mode-icon-shuffle')!;
const modeIconSingle = document.getElementById('mode-icon-single')!;
const btnPrev = document.getElementById('btn-prev')!;
const btnPlayPause = document.getElementById('btn-play-pause')!;
const deckIconPlay = document.getElementById('deck-icon-play')!;
const deckIconPause = document.getElementById('deck-icon-pause')!;
const btnNext = document.getElementById('btn-next')!;
const deckVolume = document.getElementById('deck-volume') as HTMLInputElement;

// Visuals Tab
const styleGrid = document.getElementById('style-grid')!;
const presetRow = document.getElementById('preset-row')!;
const themeRow = document.getElementById('theme-row')!;
const lyricStyleRow = document.getElementById('lyric-style-row')!;
const btnCustomWp = document.getElementById('btn-custom-wp')!;
const wpFileInput = document.getElementById('wp-file-input') as HTMLInputElement;
const btnSurprise = document.getElementById('btn-surprise')!;
const sliderOpacity = document.getElementById('slider-opacity') as HTMLInputElement;
const sliderSensitivity = document.getElementById('slider-sensitivity') as HTMLInputElement;
const sliderGlow = document.getElementById('slider-glow') as HTMLInputElement;
const valOpacity = document.getElementById('val-opacity')!;
const valSensitivity = document.getElementById('val-sensitivity')!;
const valGlow = document.getElementById('val-glow')!;
const checkLyrics = document.getElementById('check-lyrics') as HTMLInputElement;
const checkAutostart = document.getElementById('check-autostart') as HTMLInputElement;

let config: AuraConfig = { ...DEFAULT_CONFIG };
let playlists: QqPlaylist[] = [];
let activePlaylistId = '';
let activeSearchQuery = '';
let activePage = 1;
let totalSongs = 0;
let hasMoreSongs = false;
let isLoadingMore = false;
let queue: QqSong[] = [];
let currentIdx = -1;
let playMode: PlayMode = 'list';

// Audio + LRC Engine
const audio = new Audio();
audio.volume = parseFloat(deckVolume.value);
let lrcLines: LrcLine[] = [];
let lastEmittedIdx = -2;
let lrcTimer: number | null = null;
let usingFallbackClock = false;
let fallbackStartAt = 0;

function formatTime(sec: number): string {
  if (!Number.isFinite(sec) || sec <= 0) return '00:00';
  const s = Math.floor(sec);
  return `${String(Math.floor(s / 60)).padStart(2, '0')}:${String(s % 60).padStart(2, '0')}`;
}

function parseLrc(raw: string): LrcLine[] {
  const lines: LrcLine[] = [];
  const tagRe = /\[(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?\]/g;
  for (const row of raw.split(/\r?\n/)) {
    const times: number[] = [];
    let m: RegExpExecArray | null;
    tagRe.lastIndex = 0;
    while ((m = tagRe.exec(row)) !== null) {
      const min = parseInt(m[1], 10);
      const sec = parseInt(m[2], 10);
      const ms = parseInt((m[3] || '0').padEnd(3, '0').slice(0, 3), 10);
      times.push(min * 60 + sec + ms / 1000);
    }
    const text = row.replace(tagRe, '').trim();
    if (!text) continue;
    for (const t of times) lines.push({ time: t, text });
  }
  lines.sort((a, b) => a.time - b.time);
  return lines;
}

function syncDeckPlayIcon(playing: boolean) {
  deckIconPlay.classList.toggle('hidden', playing);
  deckIconPause.classList.toggle('hidden', !playing);
}

function startLrcAndProgressLoop() {
  if (lrcTimer !== null) clearInterval(lrcTimer);
  lastEmittedIdx = -2;
  lrcTimer = window.setInterval(() => {
    const cur = usingFallbackClock
      ? (performance.now() - fallbackStartAt) / 1000
      : audio.currentTime || 0;
    const dur = usingFallbackClock
      ? (lrcLines.length > 0 ? lrcLines[lrcLines.length - 1].time + 5 : 180)
      : audio.duration || 0;

    npCur.textContent = formatTime(cur);
    npDur.textContent = formatTime(dur);
    if (dur > 0) {
      npProgressFill.style.width = `${Math.min(100, (cur / dur) * 100).toFixed(1)}%`;
    }

    if (lrcLines.length === 0) return;
    let idx = -1;
    for (let i = 0; i < lrcLines.length; i++) {
      if (lrcLines[i].time <= cur + 0.15) idx = i;
      else break;
    }
    if (idx === lastEmittedIdx) return;
    lastEmittedIdx = idx;

    const song = queue[currentIdx];
    const songLabel = song ? `${song.name} - ${song.singer}` : '';
    const text = idx >= 0 ? lrcLines[idx].text : '';
    const prev = idx > 0 ? lrcLines[idx - 1].text : '';
    const next = idx >= 0 && idx + 1 < lrcLines.length ? lrcLines[idx + 1].text : '';
    invoke('push_lyric_frame', { text, prev, next, song: songLabel }).catch(() => {});
  }, 140);
}

function renderSongList() {
  listCount.textContent =
    queue.length > 0
      ? totalSongs > queue.length
        ? `${queue.length} / ${totalSongs} 首`
        : `${queue.length} 首`
      : '';
  if (queue.length === 0) {
    songListEl.innerHTML = '<div class="empty-state">暂无歌曲</div>';
    return;
  }
  songListEl.innerHTML = '';
  queue.forEach((song, idx) => {
    const btn = document.createElement('button');
    btn.className = 'song-row' + (idx === currentIdx ? ' playing' : '');
    const num = idx === currentIdx ? '▶' : String(idx + 1).padStart(2, '0');
    btn.innerHTML = `<span class="s-idx">${num}</span><span class="s-name">${song.name}</span><span class="s-artist">${song.singer}</span>`;
    btn.addEventListener('click', () => playIndex(idx));
    songListEl.appendChild(btn);
  });

  if (hasMoreSongs) {
    const moreBtn = document.createElement('button');
    moreBtn.className = 'song-row';
    moreBtn.style.justifyContent = 'center';
    moreBtn.style.color = 'rgba(255,255,255,0.6)';
    moreBtn.textContent = isLoadingMore ? '加载中…' : `加载更多 (${queue.length}/${totalSongs})`;
    moreBtn.addEventListener('click', () => loadMoreSongs());
    songListEl.appendChild(moreBtn);
  }
}

async function loadMoreSongs() {
  if (!hasMoreSongs || isLoadingMore) return;
  isLoadingMore = true;
  renderSongList();
  try {
    if (activePlaylistId) {
      const page = await invoke<QqSongPage>('qq_get_playlist_songs', {
        disstid: activePlaylistId,
        offset: queue.length,
        limit: 50,
      });
      queue = queue.concat(page.songs);
      totalSongs = page.total;
      hasMoreSongs = page.hasMore;
    } else if (activeSearchQuery) {
      activePage += 1;
      const page = await invoke<QqSongPage>('qq_search_songs', {
        query: activeSearchQuery,
        page: activePage,
      });
      queue = queue.concat(page.songs);
      totalSongs = page.total;
      hasMoreSongs = page.hasMore;
    }
  } catch {
    hasMoreSongs = false;
  } finally {
    isLoadingMore = false;
    renderSongList();
  }
}

async function playIndex(idx: number) {
  if (queue.length === 0) return;
  currentIdx = ((idx % queue.length) + queue.length) % queue.length;
  const song = queue[currentIdx];
  renderSongList();

  npTitle.textContent = `加载中: ${song.name} - ${song.singer}`;
  musicHint.classList.add('hidden');

  try {
    const rawLrc = await invoke<string>('qq_get_lyric', { songmid: song.mid });
    lrcLines = parseLrc(rawLrc);
  } catch {
    lrcLines = [];
  }

  try {
    const url = await invoke<string>('qq_get_play_url', { songmid: song.mid });
    usingFallbackClock = false;
    audio.src = url;
    await audio.play();
    npTitle.textContent = `${song.name} - ${song.singer}`;
    syncDeckPlayIcon(true);
    startLrcAndProgressLoop();
  } catch (err) {
    audio.pause();
    usingFallbackClock = true;
    fallbackStartAt = performance.now();
    npTitle.textContent = `${song.name}（仅歌词）`;
    syncDeckPlayIcon(false);
    musicHint.textContent = String(err);
    musicHint.classList.remove('hidden');
    startLrcAndProgressLoop();
  }
}

function playNext(fromEnded = false) {
  if (queue.length === 0) return;
  if (fromEnded && playMode === 'single') {
    playIndex(currentIdx);
    return;
  }
  if (playMode === 'shuffle' && queue.length > 1) {
    let next = currentIdx;
    while (next === currentIdx) {
      next = Math.floor(Math.random() * queue.length);
    }
    playIndex(next);
  } else {
    playIndex(currentIdx + 1);
  }
}

function playPrev() {
  if (queue.length === 0) return;
  if (playMode === 'shuffle' && queue.length > 1) {
    playIndex(Math.floor(Math.random() * queue.length));
  } else {
    playIndex(currentIdx - 1);
  }
}

async function loadPlaylists() {
  playlistChips.innerHTML = '<span class="muted" style="font-size:11px;padding:4px;">加载歌单中…</span>';
  try {
    playlists = await invoke<QqPlaylist[]>('qq_get_playlists');
    playlistChips.innerHTML = '';
    playlists.forEach((pl, idx) => {
      const chip = document.createElement('button');
      chip.className = 'pl-chip' + (pl.id === activePlaylistId || (!activePlaylistId && idx === 0) ? ' active' : '');
      chip.textContent = pl.name;
      chip.addEventListener('click', () => selectPlaylist(pl));
      playlistChips.appendChild(chip);
    });
    if (playlists.length > 0 && queue.length === 0) {
      selectPlaylist(playlists[0]);
    }
  } catch (err) {
    playlistChips.innerHTML = `<span class="muted" style="font-size:11px;">加载失败: ${err}</span>`;
  }
}

async function selectPlaylist(pl: QqPlaylist) {
  activePlaylistId = pl.id;
  activeSearchQuery = '';
  activePage = 1;
  listTitle.textContent = pl.name;
  playlistChips.querySelectorAll<HTMLButtonElement>('.pl-chip').forEach((c, i) => {
    c.classList.toggle('active', playlists[i]?.id === pl.id);
  });
  songListEl.innerHTML = '<div class="empty-state">正在加载歌单…</div>';
  try {
    const page = await invoke<QqSongPage>('qq_get_playlist_songs', {
      disstid: pl.id,
      offset: 0,
      limit: 50,
    });
    queue = page.songs;
    totalSongs = page.total;
    hasMoreSongs = page.hasMore;
    currentIdx = -1;
    renderSongList();
  } catch (err) {
    songListEl.innerHTML = `<div class="empty-state">加载歌单失败: ${err}</div>`;
  }
}

async function runSearch() {
  const q = searchInput.value.trim();
  if (!q) return;
  activePlaylistId = '';
  activeSearchQuery = q;
  activePage = 1;
  playlistChips.querySelectorAll('.pl-chip').forEach((c) => c.classList.remove('active'));
  listTitle.textContent = `搜索 · ${q}`;
  songListEl.innerHTML = '<div class="empty-state">搜索中…</div>';
  try {
    const page = await invoke<QqSongPage>('qq_search_songs', { query: q, page: 1 });
    queue = page.songs;
    totalSongs = page.total;
    hasMoreSongs = page.hasMore;
    currentIdx = -1;
    renderSongList();
  } catch (err) {
    songListEl.innerHTML = `<div class="empty-state">搜索失败: ${err}</div>`;
  }
}

function updateLoginUI(loggedIn: boolean, uin: string) {
  if (loggedIn) {
    accountStatus.textContent = `已登录 QQ 音乐 · ${uin || 'VIP'}`;
    btnQqLogin.textContent = '切换';
    btnQqLogout.classList.remove('hidden');
  } else {
    accountStatus.textContent = '未登录 · 扫码同步个人歌单与 VIP';
    btnQqLogin.textContent = '登录';
    btnQqLogout.classList.add('hidden');
  }
}

// Tabs
tabBar.addEventListener('click', (e) => {
  const btn = (e.target as HTMLElement).closest<HTMLButtonElement>('.seg-tab');
  if (!btn?.dataset.tab) return;
  const isMusic = btn.dataset.tab === 'music';
  tabBar.querySelectorAll('.seg-tab').forEach((b) => b.classList.toggle('active', b === btn));
  tabMusic.classList.toggle('hidden', !isMusic);
  tabVisual.classList.toggle('hidden', isMusic);
});

// Music events
btnQqLogin.addEventListener('click', () => invoke('open_qq_login'));
btnQqLogout.addEventListener('click', () => invoke('qq_logout'));
btnRefreshPlaylists.addEventListener('click', () => loadPlaylists());
searchInput.addEventListener('keydown', (e) => {
  if (e.key === 'Enter') runSearch();
});

btnPlayPause.addEventListener('click', () => {
  if (queue.length === 0) return;
  if (currentIdx < 0) {
    playIndex(0);
    return;
  }
  if (usingFallbackClock) return;
  if (audio.paused) {
    audio.play().catch(() => {});
    syncDeckPlayIcon(true);
  } else {
    audio.pause();
    syncDeckPlayIcon(false);
  }
});

btnPrev.addEventListener('click', () => playPrev());
btnNext.addEventListener('click', () => playNext(false));
audio.addEventListener('ended', () => playNext(true));

btnPlayMode.addEventListener('click', () => {
  if (playMode === 'list') {
    playMode = 'shuffle';
    btnPlayMode.title = '随机播放';
  } else if (playMode === 'shuffle') {
    playMode = 'single';
    btnPlayMode.title = '单曲循环';
  } else {
    playMode = 'list';
    btnPlayMode.title = '列表循环';
  }
  modeIconList.classList.toggle('hidden', playMode !== 'list');
  modeIconShuffle.classList.toggle('hidden', playMode !== 'shuffle');
  modeIconSingle.classList.toggle('hidden', playMode !== 'single');
});

npProgress.addEventListener('click', (e) => {
  if (usingFallbackClock || !audio.duration) return;
  const rect = npProgress.getBoundingClientRect();
  const ratio = Math.max(0, Math.min(1, (e.clientX - rect.left) / rect.width));
  audio.currentTime = ratio * audio.duration;
});

deckVolume.addEventListener('input', () => {
  audio.volume = parseFloat(deckVolume.value);
});

// Visuals events
function renderVisualUI() {
  toggleEnabled.checked = config.enabled;
  styleGrid.querySelectorAll<HTMLButtonElement>('.chip-cell').forEach((c) => {
    c.classList.toggle('active', c.dataset.style === config.style);
  });
  presetRow.querySelectorAll<HTMLButtonElement>('.thumb-cell').forEach((c) => {
    c.classList.toggle('active', c.dataset.preset === config.wallpaperPreset);
  });
  themeRow.querySelectorAll<HTMLButtonElement>('.dot-chip').forEach((c) => {
    c.classList.toggle('active', c.dataset.theme === (config.colorTheme || 'auto'));
  });
  lyricStyleRow.querySelectorAll<HTMLButtonElement>('.chip-cell').forEach((c) => {
    c.classList.toggle('active', c.dataset.lstyle === (config.lyricStyle || 'particle'));
  });
  sliderOpacity.value = String(config.opacity);
  sliderSensitivity.value = String(config.sensitivity);
  sliderGlow.value = String(config.bassGlow);
  valOpacity.textContent = `${Math.round(config.opacity * 100)}%`;
  valSensitivity.textContent = `${config.sensitivity.toFixed(2)}x`;
  valGlow.textContent = `${Math.round(config.bassGlow * 100)}%`;
  checkLyrics.checked = config.showLyrics;
  statusText.textContent = config.enabled ? '系统音频已连接' : '已暂停渲染';
}

async function commitConfig(partial: Partial<AuraConfig>) {
  config = { ...config, ...partial };
  renderVisualUI();
  try {
    await invoke('update_config', { config });
  } catch (err) {
    console.error('update_config failed:', err);
  }
}

toggleEnabled.addEventListener('change', () => commitConfig({ enabled: toggleEnabled.checked }));
styleGrid.addEventListener('click', (e) => {
  const c = (e.target as HTMLElement).closest<HTMLButtonElement>('.chip-cell');
  if (c?.dataset.style) commitConfig({ style: c.dataset.style as VisualizerStyle });
});
presetRow.addEventListener('click', (e) => {
  const c = (e.target as HTMLElement).closest<HTMLButtonElement>('.thumb-cell');
  if (c?.dataset.preset) commitConfig({ wallpaperPreset: c.dataset.preset as WallpaperPreset });
});
themeRow.addEventListener('click', (e) => {
  const c = (e.target as HTMLElement).closest<HTMLButtonElement>('.dot-chip');
  if (c?.dataset.theme) commitConfig({ colorTheme: c.dataset.theme as ColorTheme });
});
lyricStyleRow.addEventListener('click', (e) => {
  const c = (e.target as HTMLElement).closest<HTMLButtonElement>('.chip-cell');
  if (c?.dataset.lstyle) commitConfig({ lyricStyle: c.dataset.lstyle as LyricStyle });
});

btnCustomWp.addEventListener('click', () => wpFileInput.click());
wpFileInput.addEventListener('change', () => {
  const file = wpFileInput.files?.[0];
  if (!file) return;
  const kind = file.type.startsWith('video/') ? 'video' : 'image';
  const reader = new FileReader();
  reader.onload = async () => {
    if (typeof reader.result === 'string') {
      await invoke('set_custom_wallpaper', { kind, dataUrl: reader.result });
      await commitConfig({ wallpaperPreset: 'custom' });
    }
  };
  reader.readAsDataURL(file);
  wpFileInput.value = '';
});

sliderOpacity.addEventListener('input', () => commitConfig({ opacity: parseFloat(sliderOpacity.value) }));
sliderSensitivity.addEventListener('input', () => commitConfig({ sensitivity: parseFloat(sliderSensitivity.value) }));
sliderGlow.addEventListener('input', () => commitConfig({ bassGlow: parseFloat(sliderGlow.value) }));
checkLyrics.addEventListener('change', () => commitConfig({ showLyrics: checkLyrics.checked }));
checkAutostart.addEventListener('change', async () => {
  try {
    checkAutostart.checked = await invoke<boolean>('set_autostart', { enabled: checkAutostart.checked });
  } catch {
    // ignore
  }
});

const SURPRISE_COMBOS: Partial<AuraConfig>[] = [
  { wallpaperPreset: 'blackhole', style: 'orbit', colorTheme: 'sunset', lyricStyle: 'particle' },
  { wallpaperPreset: 'tunnel', style: 'galaxy', colorTheme: 'cyber', lyricStyle: 'meteor' },
  { wallpaperPreset: 'prism', style: 'mirror', colorTheme: 'ice', lyricStyle: 'wavetext' },
  { wallpaperPreset: 'alpine', style: 'bars', colorTheme: 'cyber', lyricStyle: 'particle' },
  { wallpaperPreset: 'aurora', style: 'wave', colorTheme: 'sunset', lyricStyle: 'neon' },
  { wallpaperPreset: 'amber', style: 'radial', colorTheme: 'emerald', lyricStyle: 'vertical' },
];
let surpriseIdx = 0;
btnSurprise.addEventListener('click', () => {
  commitConfig(SURPRISE_COMBOS[surpriseIdx++ % SURPRISE_COMBOS.length]);
});

btnQuit.addEventListener('click', () => invoke('quit_app'));
btnClose.addEventListener('click', () => invoke('hide_settings'));
window.addEventListener('keydown', (e) => {
  if (e.key === 'Escape') invoke('hide_settings');
});

async function init() {
  try {
    config = await invoke<AuraConfig>('get_config');
    checkAutostart.checked = await invoke<boolean>('get_autostart');
    const login = await invoke<{ loggedIn: boolean; uin: string }>('qq_login_status');
    updateLoginUI(login.loggedIn, login.uin);
  } catch {
    // preview
  }
  renderVisualUI();
  loadPlaylists();

  await listen<{ loggedIn: boolean; uin: string }>('aura-qq-login-changed', (ev) => {
    updateLoginUI(ev.payload.loggedIn, ev.payload.uin);
    loadPlaylists();
  });

  await listen<string>('aura-system-audio-status', (ev) => {
    if (ev.payload === 'active') statusText.textContent = '正在监听系统音频';
    else if (ev.payload.startsWith('err:')) statusText.textContent = '需授权「录屏与系统录音」';
  });
}

init();
