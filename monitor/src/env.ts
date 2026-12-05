/** Load keeper/.env if present (Node >= 20.12). Imported first so every other module sees the variables. */
import { existsSync } from "node:fs";

const file = new URL("../.env", import.meta.url);
if (existsSync(file) && typeof process.loadEnvFile === "function") process.loadEnvFile(file);
