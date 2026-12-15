const vscode = require('vscode');
const fs = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const { randomUUID } = require('node:crypto');

const statuses = new Set(['Working', 'Using a tool', 'Waiting for input', 'Waiting for approval', 'Ready', 'Error', 'Activity unknown']);
const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const claudeExtension = 'anthropic.claude-code';
const codexExtension = 'openai.chatgpt';
let shutdown;

async function writeJSON(file, value) {
    await fs.mkdir(path.dirname(file), { recursive: true, mode: 0o700 });
    const temporary = path.join(path.dirname(file), `.${randomUUID()}.tmp`);
    try {
        await fs.writeFile(temporary, JSON.stringify(value), { mode: 0o600, flag: 'wx' });
        await fs.rename(temporary, file);
    } finally {
        await fs.rm(temporary, { force: true });
    }
}

function activate(context) {
    if (process.platform !== 'darwin') {
        return;
    }
    const root = process.env.CHATTERBOX_DATA_DIR || path.join(os.homedir(), 'Library', 'Application Support', 'Chatterbox');
    const windowID = randomUUID();
    const manifest = path.join(root, 'editors', windowID + '.json');
    const requests = path.join(root, 'requests', windowID);
    const terminals = new Map();
    const threads = new Map();
    let focusedThread;
    let stopped = false;
    let pending;

    function addTerminal(terminal) {
        if (terminals.has(terminal)) {
            return;
        }
        const record = { id: randomUUID(), pid: undefined };
        terminals.set(terminal, record);
        Promise.resolve(terminal.processId).then(pid => {
            if (Number.isSafeInteger(pid) && pid > 0 && terminals.get(terminal) === record) {
                record.pid = pid;
            }
        }, () => {});
    }

    function registerThread({ provider, conversation, project, activity = 'Activity unknown', reveal }) {
        if (!['claude', 'codex'].includes(provider) || !uuidPattern.test(conversation)
            || typeof reveal !== 'function' || !statuses.has(activity)) {
            throw new TypeError('A thread needs a provider, conversation UUID, valid activity, and reveal callback');
        }
        const id = randomUUID();
        const registration = {
            data: {
                id,
                provider,
                conversation: conversation.toLowerCase(),
                project: typeof project === 'string' ? path.basename(project).replace(/[\x00-\x1f\x7f]/g, '').slice(0, 80) : undefined,
                activity,
                updatedAt: Date.now() / 1000
            },
            reveal
        };
        threads.set(id, registration);
        return {
            update(nextActivity) {
                if (threads.has(id) && statuses.has(nextActivity)) {
                    registration.data.activity = nextActivity;
                    registration.data.updatedAt = Date.now() / 1000;
                }
            },
            setFocused(focused) {
                if (focused && threads.has(id)) {
                    focusedThread = id;
                } else if (focusedThread === id) {
                    focusedThread = undefined;
                }
            },
            dispose() {
                threads.delete(id);
                if (focusedThread === id) {
                    focusedThread = undefined;
                }
            }
        };
    }

    async function handleRequest(filename) {
        if (!filename.endsWith('.json') || !uuidPattern.test(filename.slice(0, -5))) {
            return;
        }
        const file = path.join(requests, filename);
        let request;
        try {
            const metadata = await fs.lstat(file);
            if (!metadata.isFile() || metadata.size > 4096) {
                return;
            }
            request = JSON.parse(await fs.readFile(file, 'utf8'));
            await fs.unlink(file);
        } catch {
            return;
        }
        const age = Date.now() / 1000 - request.timestamp;
        if (request.id?.toLowerCase() + '.json' !== filename || !['route', 'window', 'claude'].includes(request.kind)
            || (request.kind !== 'window' && !uuidPattern.test(request.target)) || !(age >= -1 && age <= 5)) {
            return;
        }
        const target = request.target?.toLowerCase();
        let accepted = false;
        try {
            const terminal = [...terminals].find(([, value]) => value.id === target)?.[0];
            const thread = threads.get(target);
            if (terminal || thread || request.kind !== 'route') {
                await vscode.commands.executeCommand('workbench.action.focusWindow');
            }
            if (request.kind === 'window') {
                accepted = true;
            } else if (request.kind === 'claude') {
                accepted = await openClaudeSession(target, request.workspace);
            } else if (terminal && vscode.window.terminals.includes(terminal)) {
                terminal.show(false);
                accepted = true;
            } else if (thread) {
                accepted = (await thread.reveal()) !== false;
            }
        } catch {
            output.appendLine('VS Code could not reveal the registered chat.');
        }
        if (Date.now() / 1000 - request.timestamp < 2.8) {
            await writeJSON(path.join(root, 'replies', filename), { id: request.id, accepted });
        }
    }

    async function openClaudeSession(session, workspace) {
        if (!vscode.extensions.getExtension(claudeExtension) || typeof workspace !== 'string' || !path.isAbsolute(workspace)) {
            return false;
        }
        const folders = vscode.workspace.workspaceFolders ?? [];
        const local = folders.filter(folder => folder.uri.scheme === 'file');
        const actual = await fs.realpath(workspace).catch(() => undefined);
        const paths = await Promise.all(local.map(folder => fs.realpath(folder.uri.fsPath).catch(() => undefined)));
        if (!actual || !paths.includes(actual)) {
            return false;
        }
        const link = vscode.Uri.from({ scheme: vscode.env.uriScheme, authority: claudeExtension,
            path: '/open', query: 'session=' + session });
        return vscode.env.openExternal(link);
    }

    async function tick() {
        if (stopped || pending) {
            return;
        }
        pending = (async () => {
            await writeJSON(manifest, {
                id: windowID,
                pid: process.pid,
                timestamp: Date.now() / 1000,
                terminals: [...terminals.values()].filter(terminal => terminal.pid),
                threads: [...threads.values()].map(thread => thread.data),
                focused: vscode.window.state.focused,
                activeTerminal: terminals.get(vscode.window.activeTerminal)?.id,
                focusedThread,
                claudeExtension: Boolean(vscode.extensions.getExtension(claudeExtension)),
                codexExtension: Boolean(vscode.extensions.getExtension(codexExtension))
            });
            const files = await fs.readdir(requests).catch(error => {
                if (error.code === 'ENOENT') {
                    return [];
                }
                throw error;
            });
            for (const file of files) {
                if (stopped) {
                    break;
                }
                await handleRequest(file);
            }
        })();
        try {
            await pending;
        } catch (error) {
            if (Date.now() - lastLog > 30_000) {
                output.appendLine(`Chatterbox bridge unavailable (${error.code || error.name}).`);
                lastLog = Date.now();
            }
        } finally {
            pending = undefined;
        }
    }

    const output = vscode.window.createOutputChannel('Chatterbox');
    let lastLog = 0;
    vscode.window.terminals.forEach(addTerminal);
    context.subscriptions.push(
        output,
        vscode.window.onDidOpenTerminal(addTerminal),
        vscode.window.onDidCloseTerminal(terminal => terminals.delete(terminal))
    );
    const timer = setInterval(tick, 500);
    shutdown = async () => {
        stopped = true;
        clearInterval(timer);
        await pending?.catch(() => {});
        await fs.rm(manifest, { force: true });
        await fs.rm(requests, { force: true, recursive: true });
    };
    void tick();
    return { registerThread };
}

async function deactivate() {
    await shutdown?.();
}

module.exports = { activate, deactivate };
