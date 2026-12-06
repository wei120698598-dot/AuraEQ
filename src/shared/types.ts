export type VisualizerStyle = 'bars' | 'radial' | 'wave' | 'galaxy' | 'mirror' | 'orbit';
export type WallpaperPreset =
  | 'alpine'
  | 'amber'
  | 'aurora'
  | 'blackhole'
  | 'prism'
  | 'tunnel'
  | 'transparent'
  | 'custom';
export type ColorTheme = 'auto' | 'cyber' | 'sunset' | 'emerald' | 'ice';
export type LyricStyle = 'particle' | 'wavetext' | 'meteor' | 'kinetic' | 'cinema' | 'neon' | 'vertical';

export interface AuraConfig {
  enabled: boolean;
  style: VisualizerStyle;
  wallpaperPreset: WallpaperPreset;
  colorTheme: ColorTheme;
  lyricStyle: LyricStyle;
  opacity: number;
  sensitivity: number;
  bassGlow: number;
  showLyrics: boolean;
  qqCookie?: string;
}

export interface LyricPayload {
  text: string;
  prev?: string;
  next?: string;
  song?: string;
  source: string;
}

export const DEFAULT_CONFIG: AuraConfig = {
  enabled: true,
  style: 'bars',
  wallpaperPreset: 'alpine',
  colorTheme: 'auto',
  lyricStyle: 'particle',
  opacity: 0.92,
  sensitivity: 1.35,
  bassGlow: 0.8,
  showLyrics: true,
};
