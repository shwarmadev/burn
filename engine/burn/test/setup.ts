// Installs the Node host before each test file (vitest.config.ts "shimmed" and "burn" projects).
import { nodeHost } from "./node-host";

globalThis.__burn = nodeHost();
