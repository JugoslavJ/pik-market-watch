import { defineConfig } from "vite";

export default defineConfig({
  base: "/olx/assets/",
  build: {
    manifest: true,
    rolldownOptions: {
      input: "src/main.jsx",
      output: {
        codeSplitting: {
          groups: [
            {
              name: "charts",
              test: /[\\/]node_modules[\\/](?:echarts|zrender)[\\/]/,
            },
            {
              name: "maps",
              test: /[\\/]node_modules[\\/]maplibre-gl[\\/]/,
            },
          ],
        },
      },
    },
  },
});
