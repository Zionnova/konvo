import { defineConfig, globalIgnores } from "eslint/config";
import nextVitals from "eslint-config-next/core-web-vitals";
import nextTs from "eslint-config-next/typescript";

const eslintConfig = defineConfig([
  ...nextVitals,
  ...nextTs,
  // Override default ignores of eslint-config-next.
  globalIgnores([
    // Default ignores of eslint-config-next:
    ".next/**",
    "out/**",
    "build/**",
    "next-env.d.ts",
    // The app's generated build output (Tauri / Xcode), never source.
    "wrapper/src-tauri/target/**",
    "wrapper/src-tauri/gen/apple/build/**",
    "wrapper/node_modules/**",
  ]),
  // The app's tests and scripts are plain Node (CommonJS) programs.
  {
    files: ["wrapper/test/**/*.js", "wrapper/scripts/**/*.js", "wrapper/prototype/**/*.js"],
    rules: { "@typescript-eslint/no-require-imports": "off" },
  },
]);

export default eslintConfig;
