import { fileURLToPath, URL } from "node:url"
import react from "@vitejs/plugin-react"
import tailwindcss from "@tailwindcss/vite"
import { defineConfig } from "vitest/config"

export default defineConfig({
  plugins: [react(), tailwindcss()],
  resolve: { alias: {
    "@": fileURLToPath(new URL("./src", import.meta.url)),
    "@art": fileURLToPath(new URL("../Resources", import.meta.url)),
    "@brand": fileURLToPath(new URL("../ios/QuietDeskMobile/Assets.xcassets/QuietDeskBrand.imageset", import.meta.url)),
  } },
  build: {
    target: ["es2022", "safari17", "chrome108"],
    // Keep stable dependencies in their own chunks. Page updates keep the
    // same React tree, and even offline WebViews load from packaged assets.
    rolldownOptions: {
      output: {
        codeSplitting: {
          groups: [
            { name: "react", test: /node_modules\/(?:react|react-dom|scheduler)\//, priority: 30 },
            { name: "controls", test: /node_modules\/(?:radix-ui|@radix-ui|@floating-ui|react-remove-scroll|lucide-react)\//, priority: 20 },
          ],
        },
      },
    },
    license: { fileName: "workspace-licenses.md" },
  },
  test: { environment: "jsdom" },
})
