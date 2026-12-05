#!/usr/bin/env node
'use strict';

// Hermes AI Bridge – Node.js HTTP service providing an OpenAI-compatible API
// for the Quickshell side panel. Loopback-only on 127.0.0.1:8788.
//
// Endpoints:
//   POST /v1/chat/completions  – streaming SSE, delegates to `hermes chat`
//   GET  /sessions              – recent chat sessions list
//   GET  /history               – conversation transcript
//   GET  /history/version       – cheap version check (max message id)
//   GET  /v1/models             – model list
//
// Environment variables:
//   HERMES_BRIDGE_PORT        – listen port         (default 8788)
//   HERMES_BRIDGE_SESSION     – default session name (default 'hermes-flyout')
//   HERMES_BRIDGE_SESSION_DB  – SQLite DB path       (default ~/.hermes/state.db)
//   HERMES_BRIDGE_CWD         – working dir for hermes chat (default $HOME)

const http = require('http');
const { spawn } = require('child_process');
const path = require('path');
const url = require('url');
const os = require('os');

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

const PORT = parseInt(process.env.HERMES_BRIDGE_PORT || '8788', 10);
const DEFAULT_SESSION = process.env.HERMES_BRIDGE_SESSION || 'hermes-flyout';
const DB_PATH = process.env.HERMES_BRIDGE_SESSION_DB ||
  path.join(os.homedir(), '.hermes', 'state.db');
const WORK_DIR = process.env.HERMES_BRIDGE_CWD || os.homedir();

// Retry configuration for transient failures
const MAX_RETRIES = 8;
const RETRY_DELAY_MS = 2000;

// ---------------------------------------------------------------------------
// SQLite helper – uses the `sqlite3` CLI since we want zero native deps
// ---------------------------------------------------------------------------

/**
 * Run a read-only SQL query against the Hermes state DB.
 * Returns an array of row objects (column names from -json mode).
 */
function dbQuery(sql, params) {
  return new Promise((resolve, reject) => {
    // Build the full SQL with parameter substitution (safe for our usage –
    // all parameters are either integers or known-safe session ids).
    let finalSql = sql;
    if (params) {
      for (const [k, v] of Object.entries(params)) {
        const escaped = String(v).replace(/'/g, "''");
        finalSql = finalSql.replace(k, `'${escaped}'`);
      }
    }

    const child = spawn('sqlite3', ['-json', '-readonly', DB_PATH], {
      stdio: ['pipe', 'pipe', 'pipe'],
    });

    let stdout = '';
    let stderr = '';

    child.stdout.on('data', (d) => { stdout += d; });
    child.stderr.on('data', (d) => { stderr += d; });

    child.on('error', (err) => reject(err));
    child.on('close', (code) => {
      if (code !== 0) {
        return reject(new Error(`sqlite3 exit ${code}: ${stderr.trim()}`));
      }
      try {
        const rows = stdout.trim() ? JSON.parse(stdout) : [];
        resolve(rows);
      } catch (e) {
        reject(new Error(`JSON parse error: ${e.message}\n${stdout}`));
      }
    });

    child.stdin.write(finalSql + ';\n');
    child.stdin.end();
  });
}

// ---------------------------------------------------------------------------
// Session helpers
// ---------------------------------------------------------------------------

/**
 * Look up a session's internal id by its display_name.
 * Returns the id string or null.
 */
async function sessionIdByName(displayName) {
  const rows = await dbQuery(
    `SELECT id FROM sessions WHERE display_name = :name LIMIT 1`,
    { ':name': displayName },
  );
  return rows.length ? rows[0].id : null;
}

/**
 * Resolve a session key (display_name) to a session id.
 * Falls back to treating the key as an id if no display_name match.
 */
async function resolveSessionId(key) {
  if (!key) return null;
  const byName = await sessionIdByName(key);
  if (byName) return byName;
  // Maybe the caller already sent the raw id
  const rows = await dbQuery(
    `SELECT id FROM sessions WHERE id = :id LIMIT 1`,
    { ':id': key },
  );
  return rows.length ? rows[0].id : null;
}

// ---------------------------------------------------------------------------
// Security helpers
// ---------------------------------------------------------------------------

/** Reject requests that carry an Origin header (CORS preflight = browser). */
function checkSecurity(req, res) {
  // Block cross-origin browser requests
  if (req.headers.origin) {
    res.writeHead(403, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'Cross-origin requests are not allowed' }));
    return false;
  }
  // Ensure the Host header is loopback
  const host = (req.headers.host || '').replace(/:\d+$/, '');
  if (host && host !== '127.0.0.1' && host !== 'localhost' && host !== '::1') {
    res.writeHead(403, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'Non-loopback host rejected' }));
    return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// Utility
// ---------------------------------------------------------------------------

/** Read the full body of a request as a UTF-8 string. */
function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

/** Send a JSON response. */
function jsonResponse(res, status, data) {
  const body = JSON.stringify(data);
  res.writeHead(status, {
    'Content-Type': 'application/json',
    'Content-Length': Buffer.byteLength(body),
  });
  res.end(body);
}

/** Sleep helper for retries. */
function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

/** Generate a unique completion id. */
function completionId() {
  return 'chatcmpl-' + Date.now().toString(36) + Math.random().toString(36).slice(2, 8);
}

// ---------------------------------------------------------------------------
// POST /v1/chat/completions – streaming SSE via `hermes chat`
// ---------------------------------------------------------------------------

async function handleChatCompletions(req, res) {
  let body;
  try {
    body = JSON.parse(await readBody(req));
  } catch {
    return jsonResponse(res, 400, { error: 'Invalid JSON body' });
  }

  const messages = body.messages || [];
  if (!messages.length) {
    return jsonResponse(res, 400, { error: 'No messages provided' });
  }

  // Extract the last user message to send to hermes
  const lastUserMsg = [...messages].reverse().find((m) => m.role === 'user');
  if (!lastUserMsg || !lastUserMsg.content) {
    return jsonResponse(res, 400, { error: 'No user message found' });
  }

  // Determine session name – prefer body.session, fall back to default
  const sessionName = body.session || DEFAULT_SESSION;

  // Build hermes chat command
  const args = [
    'chat',
    '-q', lastUserMsg.content,
    '--continue', sessionName,
    '--create-if-missing',
    '--oneshot',
    '--format', 'stream-json',
    '--in', WORK_DIR,
  ];

  const id = completionId();
  const model = body.model || 'hermes';

  // Set up SSE headers
  res.writeHead(200, {
    'Content-Type': 'text/event-stream',
    'Cache-Control': 'no-cache',
    Connection: 'keep-alive',
    'X-Accel-Buffering': 'no',
  });

  /** Write one SSE data frame. */
  const sseWrite = (obj) => {
    res.write(`data: ${JSON.stringify(obj)}\n\n`);
  };

  /** Build an OpenAI-shaped streaming chunk. */
  const makeChunk = (delta, finishReason) => ({
    id,
    object: 'chat.completion.chunk',
    created: Math.floor(Date.now() / 1000),
    model,
    choices: [{ index: 0, delta, finish_reason: finishReason || null }],
  });

  // Send the initial role chunk
  sseWrite(makeChunk({ role: 'assistant' }));

  let attempt = 0;
  let success = false;

  while (attempt <= MAX_RETRIES && !success) {
    if (attempt > 0) {
      // Send a status message so the client knows we're retrying
      sseWrite(makeChunk({ content: '' }));
      await sleep(RETRY_DELAY_MS);
    }
    attempt++;

    success = await new Promise((resolve) => {
      const child = spawn('hermes', args, {
        stdio: ['ignore', 'pipe', 'ignore'],
        env: { ...process.env },
      });

      let gotOutput = false;
      let lineBuf = '';

      const processLine = (line) => {
        line = line.trim();
        if (!line) return;

        // Skip non-JSON lines (warnings, unicode prefixed lines, etc.)
        let parsed;
        try {
          parsed = JSON.parse(line);
        } catch {
          return; // ignore unparseable lines
        }

        gotOutput = true;

        if (parsed.type === 'text' && parsed.text) {
          // Content delta
          sseWrite(makeChunk({ content: parsed.text }));
        } else if (parsed.type === 'system') {
          // Tool activity – send as a status indicator
          // We encode tool starts/ends as empty content with metadata
          // so the flyout can show a thinking/working indicator
          if (parsed.subtype === 'tool_start') {
            const toolName = parsed.tool_name || parsed.name || 'tool';
            sseWrite(makeChunk({
              content: '',
              tool_status: { active: true, name: toolName },
            }));
          } else if (parsed.subtype === 'tool_end') {
            sseWrite(makeChunk({
              content: '',
              tool_status: { active: false },
            }));
          }
        } else if (parsed.type === 'result') {
          // Turn complete – handled by the close event
        }
      };

      child.stdout.on('data', (data) => {
        lineBuf += data.toString('utf8');
        const lines = lineBuf.split('\n');
        lineBuf = lines.pop(); // keep incomplete trailing line
        for (const ln of lines) processLine(ln);
      });

      child.on('error', (err) => {
        console.error(`[bridge] hermes spawn error: ${err.message}`);
        resolve(false);
      });

      child.on('close', (code) => {
        // Process any remaining buffered line
        if (lineBuf.trim()) processLine(lineBuf);

        if (code !== 0 && !gotOutput) {
          console.error(`[bridge] hermes exited with code ${code}, attempt ${attempt}`);
          resolve(false);
          return;
        }

        // Success (or at least we got output)
        resolve(true);
      });

      // If the client disconnects, kill the child
      res.on('close', () => {
        if (!child.killed) child.kill('SIGTERM');
      });
    });
  }

  // Send finish chunk and [DONE] sentinel
  sseWrite(makeChunk({}, 'stop'));
  res.write('data: [DONE]\n\n');
  res.end();
}

// ---------------------------------------------------------------------------
// GET /sessions – list recent sessions
// ---------------------------------------------------------------------------

async function handleSessions(_req, res) {
  try {
    // Get sessions, filter out cron/subagent/test sessions
    const sessions = await dbQuery(`
      SELECT id, display_name, started_at, message_count, source
      FROM sessions
      WHERE (ended_at IS NULL OR message_count > 0)
        AND COALESCE(source, '') NOT IN ('cron', 'subagent')
      ORDER BY started_at DESC
      LIMIT 50
    `);

    // Filter out test/diagnostic/probe patterns
    const skipPatterns = [
      /^test[-_]/i,
      /^diag[-_]/i,
      /^probe[-_]/i,
      /^__/,
      /health[-_]?check/i,
    ];

    const filtered = sessions.filter((s) => {
      const name = s.display_name || '';
      return !skipPatterns.some((p) => p.test(name));
    });

    // For each session, get the first user message as a title
    const result = await Promise.all(
      filtered.map(async (s) => {
        let title = s.display_name || s.id;
        try {
          const msgs = await dbQuery(
            `SELECT content FROM messages
             WHERE session_id = :sid AND role = 'user'
               AND content IS NOT NULL AND content != ''
             ORDER BY id ASC LIMIT 1`,
            { ':sid': s.id },
          );
          if (msgs.length && msgs[0].content) {
            const text = msgs[0].content.trim();
            title = text.length > 60 ? text.slice(0, 57) + '...' : text;
          }
        } catch {
          // Fall back to display_name
        }
        return {
          key: s.display_name || s.id,
          title,
          sessionId: s.id,
        };
      }),
    );

    jsonResponse(res, 200, { sessions: result });
  } catch (err) {
    console.error(`[bridge] /sessions error: ${err.message}`);
    jsonResponse(res, 500, { error: 'Failed to list sessions' });
  }
}

// ---------------------------------------------------------------------------
// GET /history?session=<key>&limit=N – conversation transcript
// ---------------------------------------------------------------------------

async function handleHistory(req, res) {
  const parsed = url.parse(req.url, true);
  const sessionKey = parsed.query.session;
  const limit = Math.min(parseInt(parsed.query.limit || '100', 10), 500);

  if (!sessionKey) {
    return jsonResponse(res, 400, { error: 'Missing session parameter' });
  }

  try {
    const sessionId = await resolveSessionId(sessionKey);
    if (!sessionId) {
      return jsonResponse(res, 200, {
        session: sessionKey,
        version: 0,
        limit,
        messages: [],
      });
    }

    // Get max message id for version
    const verRows = await dbQuery(
      `SELECT MAX(id) AS max_id FROM messages WHERE session_id = :sid`,
      { ':sid': sessionId },
    );
    const version = verRows.length ? (verRows[0].max_id || 0) : 0;

    // Get messages (user + assistant only, skip compressed summaries and empty)
    const messages = await dbQuery(
      `SELECT role, content FROM messages
       WHERE session_id = :sid
         AND role IN ('user', 'assistant')
         AND content IS NOT NULL AND content != ''
         AND _compressed_summary = 0
         AND (tool_calls IS NULL OR tool_calls = '')
       ORDER BY id DESC
       LIMIT :lim`,
      { ':sid': sessionId, ':lim': limit },
    );

    // Reverse to chronological order
    messages.reverse();

    jsonResponse(res, 200, {
      session: sessionKey,
      version,
      limit,
      messages: messages.map((m) => ({ role: m.role, content: m.content })),
    });
  } catch (err) {
    console.error(`[bridge] /history error: ${err.message}`);
    jsonResponse(res, 500, { error: 'Failed to fetch history' });
  }
}

// ---------------------------------------------------------------------------
// GET /history/version?session=<key> – cheap version check
// ---------------------------------------------------------------------------

async function handleHistoryVersion(req, res) {
  const parsed = url.parse(req.url, true);
  const sessionKey = parsed.query.session;

  if (!sessionKey) {
    return jsonResponse(res, 400, { error: 'Missing session parameter' });
  }

  try {
    const sessionId = await resolveSessionId(sessionKey);
    if (!sessionId) {
      return jsonResponse(res, 200, { session: sessionKey, version: 0 });
    }

    const rows = await dbQuery(
      `SELECT MAX(id) AS max_id FROM messages WHERE session_id = :sid`,
      { ':sid': sessionId },
    );
    const version = rows.length ? (rows[0].max_id || 0) : 0;

    jsonResponse(res, 200, { session: sessionKey, version });
  } catch (err) {
    console.error(`[bridge] /history/version error: ${err.message}`);
    jsonResponse(res, 500, { error: 'Failed to fetch version' });
  }
}

// ---------------------------------------------------------------------------
// GET /v1/models – model list
// ---------------------------------------------------------------------------

function handleModels(_req, res) {
  jsonResponse(res, 200, {
    object: 'list',
    data: [
      {
        id: 'hermes',
        object: 'model',
        created: Math.floor(Date.now() / 1000),
        owned_by: 'hermes',
      },
    ],
  });
}

// ---------------------------------------------------------------------------
// Router
// ---------------------------------------------------------------------------

const server = http.createServer(async (req, res) => {
  // Security checks
  if (!checkSecurity(req, res)) return;

  const parsed = url.parse(req.url, true);
  const pathname = parsed.pathname;
  const method = req.method.toUpperCase();

  try {
    // CORS preflight (shouldn't reach here due to Origin check, but be safe)
    if (method === 'OPTIONS') {
      res.writeHead(204);
      return res.end();
    }

    if (method === 'POST' && pathname === '/v1/chat/completions') {
      return await handleChatCompletions(req, res);
    }
    if (method === 'GET' && pathname === '/sessions') {
      return await handleSessions(req, res);
    }
    if (method === 'GET' && pathname === '/history/version') {
      return await handleHistoryVersion(req, res);
    }
    if (method === 'GET' && pathname === '/history') {
      return await handleHistory(req, res);
    }
    if (method === 'GET' && pathname === '/v1/models') {
      return handleModels(req, res);
    }

    // Health check
    if (method === 'GET' && (pathname === '/' || pathname === '/health')) {
      return jsonResponse(res, 200, { status: 'ok', service: 'hermes-ai-bridge' });
    }

    jsonResponse(res, 404, { error: 'Not found' });
  } catch (err) {
    console.error(`[bridge] Unhandled error on ${method} ${pathname}: ${err.message}`);
    if (!res.headersSent) {
      jsonResponse(res, 500, { error: 'Internal server error' });
    }
  }
});

// ---------------------------------------------------------------------------
// Start
// ---------------------------------------------------------------------------

server.listen(PORT, '127.0.0.1', () => {
  console.log(`[hermes-ai-bridge] Listening on http://127.0.0.1:${PORT}`);
  console.log(`[hermes-ai-bridge] Default session: ${DEFAULT_SESSION}`);
  console.log(`[hermes-ai-bridge] DB: ${DB_PATH}`);
  console.log(`[hermes-ai-bridge] CWD for hermes: ${WORK_DIR}`);
});

// Graceful shutdown
process.on('SIGTERM', () => {
  console.log('[hermes-ai-bridge] SIGTERM received, shutting down...');
  server.close(() => process.exit(0));
});
process.on('SIGINT', () => {
  console.log('[hermes-ai-bridge] SIGINT received, shutting down...');
  server.close(() => process.exit(0));
});
