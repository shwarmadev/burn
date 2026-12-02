// node:child_process for credits.ts. Its only use is readLiveClaude (the Claude CLI's keychain item), which Burn never
// passes to pollClaudeCredits: the server's sampler reads the keychain through the host instead (engine.ts liveClaude). Any
// call fails as "unreadable".
export function execFile(_file: string, _args: string[], _options: unknown, done: (err: Error | null, stdout: string) => void): void {
  done(new Error("Burn never runs programs"), "");
}
