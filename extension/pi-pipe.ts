/**
 * pi-pipe — bridges a live pi session to pipe-bridge.
 *
 * Runs inside the pi process. Registers the session with the bridge, streams
 * pi events upstream, and applies remote prompts/steer/abort from iOS downstream.
 *
 * Config (env): PIPE_BRIDGE_URL (default wss://127.0.0.1:7473/ws), PIPE_BRIDGE_TOKEN.
 * Without a token the extension is inert.
 */
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { readFileSync, appendFileSync, realpathSync } from "node:fs";
import { createRequire } from "node:module";
import { homedir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

// This file is symlinked into ~/.pi/agent/extensions, so a bare `import "undici"`
// would resolve node_modules relative to the symlink instead of this repo.
const { Agent, WebSocket: UndiciWebSocket } =
	createRequire(realpathSync(fileURLToPath(import.meta.url)))("undici") as typeof import("undici");

// Config/log dir: $XDG_CONFIG_HOME/pipe, else ~/.config/pipe.
function configDir(): string {
	const xdg = process.env.XDG_CONFIG_HOME;
	return join(xdg && xdg.length > 0 ? xdg : join(homedir(), ".config"), "pipe");
}

const LOG = join(configDir(), "pi-pipe.log");
function log(...args: unknown[]) {
	try {
		appendFileSync(LOG, `${new Date().toISOString()} ${args.map((a) => (typeof a === "string" ? a : JSON.stringify(a))).join(" ")}\n`);
	} catch { /* ignore */ }
}

// Read shared bridge config ($XDG_CONFIG_HOME/pipe/bridge.json, else
// ~/.config/pipe/bridge.json) so any pi session connects without needing env
// vars. Env vars override the file. Falls back to the legacy
// ~/.pipe-bridge/config.json for pre-migration setups.
function readBridgeConfig(): { token?: string; url?: string } {
	for (const path of [
		join(configDir(), "bridge.json"),
		join(homedir(), ".pipe-bridge", "config.json"),
	]) {
		try {
			const cfg = JSON.parse(readFileSync(path, "utf8"));
			return { token: cfg.token, url: cfg.url };
		} catch { /* try next */ }
	}
	return {};
}

// Only event types that clients actually consume are forwarded. Events like
// turn_end / agent_end / message_start carry the whole conversation context
// (BoundaryState.context, messages[]) and must never be sent over the wire.
const FORWARDED_EVENTS = [
	"message_update",
	"message_end",
	"tool_execution_start",
	"tool_execution_end",
	"agent_start",
	"agent_end",
	"agent_settled",
	"session_tree",
	"session_before_compact",
	"session_compact",
	"session_compact_failed",
	"ui_prompt_start",
	"ui_prompt_end",
] as const;

export default function (pi: ExtensionAPI) {
	const fileCfg = readBridgeConfig();
	const url = process.env.PIPE_BRIDGE_URL ?? fileCfg.url ?? "wss://127.0.0.1:7473/ws";
	const token = process.env.PIPE_BRIDGE_TOKEN ?? fileCfg.token;
	log("factory loaded; token:", token ? "yes" : "NO", "url:", url);
	if (!token) return; // not configured → inert

	let ws: import("undici").WebSocket | null = null;
	let meta: Record<string, unknown> | null = null;
	// Name event that can fire before session_start installs `meta`.
	let pendingName: string | undefined;
	let running = false;
	let reconnectDelay = 1000;
	let stopped = false;
	let switching = false;
	let sessionManager: any = null;
	let ctxRef: any = null;
	let retryTimer: ReturnType<typeof setTimeout> | null = null;
	let reloadNoticePending = false;

	const send = (obj: unknown) => {
		if (ws && ws.readyState === UndiciWebSocket.OPEN) ws.send(JSON.stringify(obj));
	};
	const sendNotice = (text: string) => {
		if (!meta) return;
		try { send({ type: "event", sessionID: (meta as any).id, event: { type: "notice", text } }); } catch { /* ignore */ }
	};

	// Push current context usage (tokens / contextWindow / percent) to clients.
	const sendUsage = () => {
		if (!meta) return;
		try {
			const u = ctxRef && typeof ctxRef.getContextUsage === "function" ? ctxRef.getContextUsage() : undefined;
			if (!u) return;
			send({
				type: "usage",
				sessionID: (meta as any).id,
				usage: {
					tokens: typeof u.tokens === "number" ? u.tokens : null,
					contextWindow: typeof u.contextWindow === "number" ? u.contextWindow : 0,
					percent: typeof u.percent === "number" ? u.percent : null,
				},
			});
		} catch { /* ignore */ }
	};

	// Heavy content (thinking, tool calls/results) is truncated to stubs by
	// default; clients fetch the full entry on demand via get_entry. Plain text
	// (the actual conversation) is always kept.
	const base64Bytes = (data: unknown): number => {
		if (typeof data !== "string") return 0;
		const pad = data.endsWith("==") ? 2 : data.endsWith("=") ? 1 : 0;
		return Math.max(0, Math.floor((data.length * 3) / 4) - pad);
	};
	const shortPath = (p: string): string => {
		const home = process.env.HOME || homedir();
		return p.startsWith(home) ? "~" + p.slice(home.length) : p;
	};
	const oneLine = (v: string, max = 90): string => {
		const first = v.split("\n")[0].trim();
		return first.length > max ? first.slice(0, max - 1) + "…" : first;
	};
	// Compact one-line argument preview so clients can show "read ~/x.png"
	// like the desktop TUI instead of a bare tool name.
	const summarizeArgs = (toolName: string, args: any): string => {
		if (!args || typeof args !== "object") return "";
		const str = (k: string) => (typeof args[k] === "string" ? (args[k] as string) : "");
		if (str("path")) return oneLine(shortPath(str("path")));
		if (str("command")) return oneLine(str("command"));
		if (str("pattern")) return oneLine(str("pattern") + (str("path") ? " · " + shortPath(str("path")) : ""));
		if (str("url")) return oneLine(str("url"));
		for (const v of Object.values(args)) {
			if (typeof v === "string" && v) return oneLine(shortPath(v));
		}
		return "";
	};
	const stubBlock = (b: any): any => {
		if (b?.type === "thinking" && typeof b.thinking === "string" && b.thinking.length > 0) {
			return { type: "thinking", truncated: true, chars: b.thinking.length };
		}
		if (b?.type === "toolCall") {
			return { type: "toolCall", truncated: true, name: b.name, id: b.id };
		}
		if (b?.type === "image") {
			// Image blocks carry base64 data; keep only metadata, clients fetch the
			// full entry on demand via get_entry(entryId).
			return {
				type: "image",
				truncated: true,
				mimeType: typeof b.mimeType === "string" ? b.mimeType : "image/*",
				bytes: base64Bytes(b.data),
			};
		}
		return b;
	};
	const sanitizeContent = (content: any): any =>
		Array.isArray(content) ? content.map(stubBlock) : content;

	const clientHistory = (entries: unknown[], summaries?: Map<string, string>): unknown[] =>
		entries.map((e: any) => {
			const role = e?.message?.role;
			if ((role === "assistant" || role === "user") && Array.isArray(e.message.content)) {
				return { ...e, message: { ...e.message, content: sanitizeContent(e.message.content) } };
			}
			if (role === "toolResult") {
				const m = e.message;
				const summary = summaries?.get(m.toolCallId);
				return { ...e, message: {
					role: "toolResult",
					toolCallId: m.toolCallId,
					toolName: m.toolName,
					isError: m.isError,
					truncated: true,
					...(summary ? { toolSummary: summary } : {}),
				} };
			}
			if (role === "user" || role === "assistant" || role === "toolResult") return e;
			// Never ship system/custom/compaction entries (same invariant as live events).
			return null;
		}).filter((e) => e !== null);

	// Sanitize a live event so streaming carries no heavy thinking/tool content.
	// Returns null for events that should be dropped entirely.
	const sanitizeEvent = (event: any): any => {
		if (!event || typeof event !== "object") return event;
		switch (event.type) {
			case "message_end": {
				const m = event.message;
				if (!m) return null;
				// Only conversation roles matter; system/custom messages can be huge.
				if (m.role !== "user" && m.role !== "assistant" && m.role !== "toolResult") return null;
				if (m.role === "toolResult") {
					// Tool results can include images / huge output; only the stub is needed.
					return { type: "message_end", message: { role: "toolResult", toolCallId: m.toolCallId, toolName: m.toolName, isError: m.isError, truncated: true } };
				}
				return { type: "message_end", message: { ...m, content: sanitizeContent(m.content) } };
			}
			case "message_update": {
				const ame = event.assistantMessageEvent;
				if (!ame || ame.type !== "text_delta") return null; // drop thinking/tool deltas
				return { type: "message_update", assistantMessageEvent: { type: "text_delta", delta: ame.delta } };
			}
			case "tool_execution_start": {
				const summary = summarizeArgs(event.toolName, event.args);
				return { type: "tool_execution_start", toolName: event.toolName, toolCallId: event.toolCallId, ...(summary ? { summary } : {}) };
			}
			case "tool_execution_end": {
				return { type: event.type, toolName: event.toolName, toolCallId: event.toolCallId, isError: event.isError, truncated: true };
			}
			case "agent_start":
				return { type: "agent_start" };
			case "agent_end":
				return { type: "agent_end" };
			case "agent_settled":
				return { type: "agent_settled", aborted: !!event.aborted };
			case "session_tree":
				return { type: "session_tree", newLeafId: event.newLeafId ?? null, oldLeafId: event.oldLeafId ?? null };
			case "session_before_compact":
				return { type: "session_before_compact", reason: event.reason };
			case "ui_prompt_start":
			case "ui_prompt_end":
				return { type: event.type, kind: event.kind, title: event.title };
			case "session_compact":
				return { type: event.type, reason: event.reason };
			case "session_compact_failed":
				return { type: event.type, reason: event.reason, errorMessage: event.errorMessage, aborted: event.aborted };
			default:
				return null;
		}
	};

	const PAGE = 50;
	// Tail pagination: latest `limit` entries (or the page before cursor `before`).
	const buildPage = (branch: any[], limit: number, before?: string, summaries?: Map<string, string>) => {
		let end = branch.length;
		if (before) { const i = branch.findIndex((e) => e?.id === before); if (i >= 0) end = i; }
		const start = Math.max(0, end - limit);
		return { entries: clientHistory(branch.slice(start, end), summaries), hasMore: start > 0, before: branch[start]?.id, total: branch.length };
	};

	const register = () => {
		// pi may apply --name after session_start; refresh before registering.
		try {
			const n = sessionManager?.getSessionName?.();
			if (meta && n) (meta as any).name = n;
		} catch { /* ignore */ }
		// No history in register: bridge is a pure router, clients fetch pages via get_history.
		send({ type: "register", role: "extension", token, session: meta, status: running ? "running" : "idle" });
	};

	let wsAgent: Agent | null = null;

	const connect = () => {
		if (stopped) return;
		if (ws && (ws.readyState === UndiciWebSocket.CONNECTING || ws.readyState === UndiciWebSocket.OPEN)) return;
		log("connect attempt →", url);
		// Encryption-only TLS: same trust model as iOS / gost's InsecureSkipVerify.
		// The per-connection Agent keeps this from touching any process-wide TLS state.
		let dispatcher: Agent | undefined;
		if (url.startsWith("wss://")) dispatcher = new Agent({ connect: { rejectUnauthorized: false } });
		let sock: UndiciWebSocket;
		try {
			sock = new UndiciWebSocket(url, dispatcher ? { dispatcher } : undefined);
		} catch (e) {
			if (dispatcher) dispatcher.destroy().catch(() => {});
			log("WS create failed:", String(e));
			scheduleReconnect();
			return;
		}
		wsAgent = dispatcher ?? null;
		ws = sock;
		const releaseAgent = () => {
			if (wsAgent && wsAgent === dispatcher) {
				wsAgent.destroy().catch(() => {});
				wsAgent = null;
			}
		};
		// Handlers are bound to this exact socket: a stale socket's late events
		// (e.g. the old WS closing after a reload reconnect) must be ignored.
		sock.onopen = () => {
			if (ws !== sock) return;
			reconnectDelay = 1000;
			log("WS open; registering", (meta as any)?.id);
			register();
			sendUsage();
			if (reloadNoticePending) {
				reloadNoticePending = false;
				sendNotice("✓ Extensions reloaded");
			}
		};
		sock.onmessage = (ev) => {
			if (ws !== sock) return;
			let msg: any;
			try {
				msg = JSON.parse(typeof ev.data === "string" ? ev.data : ev.data.toString());
			} catch {
				return;
			}
			try {
				handleDownstream(msg);
			} catch (e) {
				// Never let a downstream handling error crash the pi process.
				log("downstream handler failed:", String(e));
			}
		};
		sock.onclose = () => {
			if (ws !== sock) return;
			ws = null;
			releaseAgent();
			log("WS closed; reconnect in", reconnectDelay);
			scheduleReconnect();
		};
		sock.onerror = () => {
			if (ws !== sock) return;
			try {
				sock.close();
			} catch {}
		};
	};

	const scheduleReconnect = () => {
		if (stopped || switching || retryTimer) return;
		retryTimer = setTimeout(() => { retryTimer = null; connect(); }, reconnectDelay);
		reconnectDelay = Math.min(reconnectDelay * 2, 15000);
	};

	const handleDownstream = (msg: any) => {
		switch (msg.type) {
			case "prompt":
			case "steer":
			case "followup": {
				const text = typeof msg.message === "string" ? msg.message : "";
				const images = Array.isArray(msg.images)
					? msg.images
						.filter((i: any) => i && typeof i.data === "string" && i.data.length > 0 && typeof i.mimeType === "string")
						.slice(0, 4)
						.map((i: any) => ({ type: "image", data: i.data, mimeType: i.mimeType }))
					: [];
				if (!text && images.length === 0) break;
				const content: any = images.length
					? [...(text ? [{ type: "text", text }] : []), ...images]
					: text;
				try {
					if (msg.type === "prompt") {
						// While the agent is already processing, a plain sendUserMessage throws;
						// queue the message as a follow-up instead.
						const busy = running || (ctxRef && typeof ctxRef.isIdle === "function" && !ctxRef.isIdle());
						const p = busy ? pi.sendUserMessage(content, { deliverAs: "followUp" }) : pi.sendUserMessage(content);
						void p?.catch?.((e: unknown) => log("prompt failed:", String(e)));
					} else {
						const deliverAs = msg.type === "steer" ? "steer" : "followUp";
						const p = pi.sendUserMessage(content, { deliverAs });
						void p?.catch?.((e: unknown) => log(msg.type + " failed:", String(e)));
					}
				} catch (e) {
					log(msg.type + " failed:", String(e));
				}
				break;
			}
			case "abort": {
				// abort() lives on the event context, not on ExtensionAPI.
				try {
					if (ctxRef && typeof ctxRef.abort === "function") ctxRef.abort();
					else log("abort: ctx not ready");
				} catch (e) {
					log("abort failed:", String(e));
				}
				break;
			}
			case "get_history": {
				if (!sessionManager || !meta) break;
				let branch: any[] = [];
				try { branch = sessionManager.getBranch(); } catch { branch = []; }
				const limit = Math.min(Math.max(msg.limit || PAGE, 1), 500);
				// Tool call argument summaries keyed by toolCallId (for "read ~/x.png").
				const summaries = new Map<string, string>();
				for (const entry of branch) {
					const m = entry?.message;
					if (m?.role !== "assistant" || !Array.isArray(m.content)) continue;
					for (const b of m.content) {
						if (b?.type === "toolCall" && b.id) summaries.set(b.id, summarizeArgs(b.name, b.arguments));
					}
				}
				const page = buildPage(branch, limit, msg.before, summaries);
				log("get_history →", page.entries.length, "hasMore", page.hasMore, "total", page.total);
				send({ type: "history", sessionID: (meta as any).id, reqId: msg.reqId, entries: page.entries, hasMore: page.hasMore, before: page.before, total: page.total });
				break;
			}
			case "get_usage": {
				sendUsage();
				break;
			}
			case "get_entry": {
				if (!sessionManager || !meta) break;
				let entries: any[] = [];
				try { entries = sessionManager.getBranch(); } catch { entries = []; }
				const entry = entries.find((e) => e?.id === msg.entryId) ?? null;
				log("get_entry", msg.entryId, "→", entry ? "found" : "missing");
				send({ type: "entry", sessionID: (meta as any).id, entryId: msg.entryId, entry });
				break;
			}
			case "reload": {
				log("reload requested");
				// ctx.reload() is only available on command context; dispatch our own
				// registered command so pi runs it with a command ctx. This tears down
				// the current extension runtime (session_shutdown closes our WS) and a
				// fresh instance reconnects and sends the "reloaded" notice.
				try {
					pi.sendUserMessage("/pipe-reload", { expandPromptTemplates: true });
				} catch (e: any) {
					const msg = e?.message ?? String(e);
					log("reload failed:", msg);
					sendNotice("✗ Reload failed: " + msg);
				}
				break;
			}
			case "compact": {
				if (!ctxRef) break;
				log("compact requested");
				try {
					const opts: any = msg.message ? { customInstructions: msg.message } : {};
					// Compaction result carries an estimate; pi's getContextUsage() returns
					// null until the next LLM response, so push the estimate explicitly.
					opts.onComplete = (result: any) => {
						try {
							const est = typeof result?.estimatedTokensAfter === "number" ? result.estimatedTokensAfter : null;
							if (est == null || !meta || !ctxRef) return;
							const u = ctxRef.getContextUsage();
							const cw = typeof u?.contextWindow === "number" ? u.contextWindow : 0;
							if (cw <= 0) return;
							send({
								type: "usage",
								sessionID: (meta as any).id,
								usage: { tokens: est, contextWindow: cw, percent: (est / cw) * 100, estimated: true },
							});
						} catch { /* ignore */ }
					};
					opts.onError = (err: Error) => log("compact error:", String(err));
					ctxRef.compact(opts);
				} catch (e) {
					log("compact failed:", String(e));
				}
				break;
			}
			case "name": {
				if (typeof msg.message !== "string") break;
				log("set session name:", msg.message);
				try { pi.setSessionName(msg.message); } catch (e) { log("setSessionName failed:", String(e)); }
				break;
			}
			case "list_models": {
				if (!ctxRef || !meta) break;
				const sid = (meta as any).id;
				try {
					const scoped = Array.isArray(ctxRef.scopedModels) ? ctxRef.scopedModels : [];
					const raw: any[] = scoped.length > 0
						? scoped.map((s: any) => s?.model).filter(Boolean)
						: (ctxRef.modelRegistry?.getAvailable?.() ?? []);
					const seen = new Set<string>();
					const models: any[] = [];
					for (const m of raw) {
						if (!m || !m.provider || !m.id) continue;
						const key = `${m.provider}/${m.id}`;
						if (seen.has(key)) continue;
						seen.add(key);
						models.push({
							provider: m.provider,
							id: m.id,
							name: m.name ?? m.id,
							contextWindow: typeof m.contextWindow === "number" ? m.contextWindow : 0,
							reasoning: !!m.reasoning,
						});
					}
					const cur = ctxRef.model;
					send({
						type: "models",
						sessionID: sid,
						reqId: msg.reqId,
						current: cur ? `${cur.provider}/${cur.id}` : null,
						models,
					});
				} catch (e) {
					send({ type: "error", sessionID: sid, reqId: msg.reqId, error: "list_models failed: " + String(e) });
				}
				break;
			}
			case "set_model": {
				if (!ctxRef || !meta) break;
				const sid = (meta as any).id;
				const provider = typeof msg.provider === "string" ? msg.provider : "";
				const modelId = typeof msg.modelId === "string" ? msg.modelId : "";
				try {
					const m = provider && modelId ? ctxRef.modelRegistry?.find?.(provider, modelId) : undefined;
					if (!m) {
						send({ type: "error", sessionID: sid, reqId: msg.reqId, error: `model not found: ${provider}/${modelId}` });
						break;
					}
					log("set model:", `${provider}/${modelId}`);
					pi.setModel(m).then((ok: boolean) => {
						if (ok) {
							send({ type: "model_changed", sessionID: sid, reqId: msg.reqId, provider, modelId });
						} else {
							send({ type: "error", sessionID: sid, reqId: msg.reqId, error: `no credentials for provider ${provider}` });
						}
					}).catch((e: any) => {
						send({ type: "error", sessionID: sid, reqId: msg.reqId, error: "set_model failed: " + String(e) });
					});
				} catch (e) {
					send({ type: "error", sessionID: sid, reqId: msg.reqId, error: "set_model failed: " + String(e) });
				}
				break;
			}
		}
	};

	// Internal command backing the iOS /reload action: command handlers get an
	// ExtensionCommandContext (with reload()), unlike event handlers.
	pi.registerCommand("pipe-reload", {
		description: "Reload pi extensions and resources (used by Pipe)",
		handler: async (_args, ctx) => {
			try {
				await ctx.reload();
			} catch (e: any) {
				const msg = e?.message ?? String(e);
				log("reload failed:", msg);
				sendNotice("✗ Reload failed: " + msg);
			}
		},
	});

	pi.on("session_start", async (_event, ctx) => {
		const reason = (_event as any)?.reason;
		log("session_start reason:", reason);
		if (reason === "reload") reloadNoticePending = true;
		stopped = false; // reset on (re)start so resume/new/reload reconnect
		switching = false;
		if (retryTimer) { clearTimeout(retryTimer); retryTimer = null; }
		try {
			const sm = ctx.sessionManager;
			sessionManager = sm;
			ctxRef = ctx;
			try {
				running = !ctx.isIdle();
			} catch {
				running = false;
			}
			const prevSessionID = (meta as any)?.id;
			meta = {
				id: sm.getSessionId(),
				name: sm.getSessionName() ?? pendingName ?? undefined,
				cwd: sm.getCwd(),
				model: (ctx as any).model?.id ?? undefined,
				sessionFile: sm.getSessionFile() ?? undefined,
			};
			try {
				sm.getBranch();
			} catch {
				/* ignore */
			}
			log("session meta id:", (meta as any).id);
			// Session replaced without a shutdown (or a stale open socket): start
			// a fresh connection so the bridge registers the new session id.
			if (ws && prevSessionID && prevSessionID !== (meta as any).id) {
				try { ws.close(); } catch {}
				ws = null;
				if (wsAgent) {
					wsAgent.destroy().catch(() => {});
					wsAgent = null;
				}
			}
			connect();
		} catch (e) {
			log("session_start handler failed:", String(e));
		}
	});

	for (const name of FORWARDED_EVENTS) {
		pi.on(name as any, async (event: unknown) => {
			if (!meta) return;
			const clean = sanitizeEvent(event);
			if (clean === null) return;
			send({ type: "event", sessionID: (meta as any).id, event: clean });
			// Report running/idle transitions so clients (session list, status) reflect them.
			if (name === "agent_start" && !running) {
				running = true;
				send({ type: "status", sessionID: (meta as any).id, status: "running" });
			} else if (name === "agent_settled" && running) {
				running = false;
				send({ type: "status", sessionID: (meta as any).id, status: "idle" });
			}
			// Usage is persisted after the extension event — refresh on next tick.
			const isAssistantEnd = name === "message_end" && (event as any)?.message?.role === "assistant";
			if (isAssistantEnd || name === "agent_settled") {
				setTimeout(sendUsage, 0);
			} else if (name === "session_compact" || name === "session_compact_failed") {
				// Compaction entry is already persisted when this fires; send now so an
				// optional onComplete estimate (iOS-triggered) can supersede it.
				sendUsage();
			}
		});
	}

	pi.on("session_info_changed", async (event: any) => {
		pendingName = event.name ?? undefined;
		if (!meta) return;
		(meta as any).name = event.name ?? undefined;
		send({ type: "meta", sessionID: (meta as any).id, session: meta });
	});

	// Input submitted from the desktop TUI / RPC while a run is streaming: a
	// queued steer or follow-up. pi's queue_update is not exposed to extensions,
	// so this is how remote clients learn about queue additions typed elsewhere.
	// Our own sendUserMessage calls arrive with source "extension" → ignore.
	pi.on("input", async (event: any) => {
		if (!meta) return;
		if (!event || event.source === "extension") return;
		const behavior = event.streamingBehavior;
		if (behavior !== "steer" && behavior !== "followUp") return;
		if (typeof event.text !== "string" || event.text.length === 0) return;
		send({ type: "event", sessionID: (meta as any).id, event: { type: "input", text: event.text, streamingBehavior: behavior, source: event.source } });
	});

	pi.on("model_select", async (event: any) => {
		if (!meta) return;
		const modelId = event?.model?.id;
		if (!modelId || (meta as any).model === modelId) return;
		(meta as any).model = modelId;
		send({ type: "meta", sessionID: (meta as any).id, session: meta });
		setTimeout(sendUsage, 0);
	});

	pi.on("session_shutdown" as any, async (_event: any) => {
		const reason = _event?.reason;
		log("session_shutdown reason:", reason);
		// Only a real quit permanently stops us; resume/new/reload/fork will
		// fire session_start again and must reconnect. Unknown reasons are
		// treated as an exit so we never loop reconnecting against a dead runtime.
		if (reason === "reload" || reason === "new" || reason === "resume" || reason === "fork") {
			switching = true; // suppress auto-reconnect until next session_start
		} else {
			stopped = true;
		}
		if (retryTimer) { clearTimeout(retryTimer); retryTimer = null; }
		try {
			ws?.close();
		} catch {}
		ws = null;
		if (wsAgent) {
			wsAgent.destroy().catch(() => {});
			wsAgent = null;
		}
	});
}