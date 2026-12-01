import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

// The browser only ever calls /api on the UI's own origin. Vite forwards those
// requests to the backend set in HANDOFF_API, so two UIs on one machine can
// talk to two different backends without any CORS setup.
const target = process.env.HANDOFF_API || 'http://localhost:8080';

export default defineConfig({
  plugins: [react()],
  server: {
    proxy: {
      '/api': {
        target,
        changeOrigin: true,
        // Big file uploads and the long-running /send call must not time out in the proxy
        timeout: 0,
        proxyTimeout: 0,
        configure: (proxy) => {
          // The request now comes from the proxy, not the browser's origin
          proxy.on('proxyReq', (proxyReq) => proxyReq.removeHeader('origin'));
        },
      },
    },
  },
});
