import { defineConfig } from 'vite';
import { resolve } from 'path';

export default defineConfig({
  clearScreen: false,
  server: {
    port: 1425,
    strictPort: true,
  },
  build: {
    target: 'safari15',
    minify: 'esbuild',
    rollupOptions: {
      input: {
        wallpaper: resolve(__dirname, 'wallpaper.html'),
        settings: resolve(__dirname, 'settings.html'),
      },
    },
  },
});
