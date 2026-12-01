// Installed at document start in locally served canvas apps.
(() => {
    "use strict";
    if (location.protocol !== "https:" || !/^[a-z0-9-]+\.apps\.jarvis\.invalid$/.test(location.hostname)) return;

    function validate(value, schema, path = "arguments") {
        if (!schema || typeof schema !== "object") return;
        const type = value === null ? "null" : Array.isArray(value) ? "array" : typeof value;
        const types = [schema.type].flat();
        if (schema.type && !types.includes(type) && !(types.includes("integer") && Number.isInteger(value)))
            throw Error(path + " has the wrong type");
        if (schema.enum && !schema.enum.some(item => JSON.stringify(item) === JSON.stringify(value)))
            throw Error(path + " is outside the allowed choices");
        if (type === "object") {
            for (const key of schema.required || [])
                if (!Object.hasOwn(value, key)) throw Error(path + " requires " + key);
            for (const [key, entry] of Object.entries(value)) {
                if (Object.hasOwn(schema.properties || {}, key)) validate(entry, schema.properties[key], path + "." + key);
                else if (schema.additionalProperties === false) throw Error("Unexpected " + path + "." + key);
            }
        } else if (type === "array") {
            value.forEach((entry, index) => validate(entry, schema.items, path + "[" + index + "]"));
        }
    }

    // Supply the imperative, same-document WebMCP API on WebKit versions that lack it.
    const hasNativeContext = Boolean(document.modelContext);
    if (!hasNativeContext) {
        const registered = new Map();
        const context = Object.assign(new EventTarget(), {
            async registerTool(tool, options = {}) {
                const {name, description, execute} = tool;
                if (typeof name !== "string" || !/^[A-Za-z0-9_.-]{1,128}$/.test(name) ||
                    typeof description !== "string" || !description.trim() || typeof execute !== "function")
                    throw Error("Invalid WebMCP tool");
                options.signal?.throwIfAborted();
                if (registered.has(name)) throw Error("Duplicate WebMCP tool: " + name);
                const info = Object.freeze({name, description, inputSchema: structuredClone(tool.inputSchema || {type:"object"}), origin:location.origin, source:window});
                registered.set(name, {info, execute});
                options.signal?.addEventListener("abort", () => {
                    registered.delete(name);
                    context.dispatchEvent(new Event("toolchange"));
                }, {once:true});
                context.dispatchEvent(new Event("toolchange"));
            },
            async getTools() {
                return Array.from(registered.values(), item => item.info);
            },
            async executeTool(info, args = {}, options = {}) {
                const item = registered.get(info.name);
                if (!item || item.info !== info) throw Error("This tool is no longer registered");
                options.signal?.throwIfAborted();
                validate(args, info.inputSchema);
                const result = await item.execute(args, {signal: options.signal || new AbortController().signal});
                return JSON.stringify(result ?? null);
            }
        });
        Object.defineProperty(document, "modelContext", {value:context});
    }

    // Keep app-owned localStorage keys separate from values exposed through WebMCP.
    const statePrefix = "jarvis.state.v1:";
    function storageKey(key) {
        if (typeof key !== "string" || !key.trim() || key.length > 128) throw Error("Provide a key of 1 to 128 characters");
        return statePrefix + key;
    }
    const state = Object.freeze({
        read(key) {
            const encoded = localStorage.getItem(storageKey(key));
            return encoded === null ? null : JSON.parse(encoded);
        },
        write(key, value) {
            const name = storageKey(key);
            const encoded = JSON.stringify(value);
            if (encoded === undefined) throw Error("State must be a JSON value");
            localStorage.setItem(name, encoded);
            window.dispatchEvent(new CustomEvent("jarvisstatechange", {detail:{key, value:JSON.parse(encoded)}}));
        }
    });
    Object.defineProperty(window, "jarvisState", {value:state});
    // Track user interactions vs. agent WebMCP calls so the assistant knows when the user made a move.
    let agentActingDepth = 0;
    let userInteractionSeq = 0;
    let userActionCountSinceAgent = 0;
    let lastUserAction = null;
    let lastAgentToolAt = null;
    let pendingInteractionTimer = null;
    let lastPostedAt = 0;

    function compactText(raw) {
        return String(raw || "").replace(/\s+/g, " ").trim().slice(0, 1200);
    }

    function diffWords(before, after) {
        if (!after || before === after) return "";
        const beforeParts = new Set(before.split(/\s+/).filter(Boolean));
        const added = after.split(/\s+/).filter(w => w && !beforeParts.has(w));
        if (added.length > 0) return added.slice(0, 10).join(" ").slice(0, 80);
        return after.slice(0, 80);
    }

    function elementLabel(el) {
        if (!el || !(el instanceof Element)) return "";
        return (
            el.getAttribute("aria-label") ||
            el.labels?.[0]?.innerText ||
            el.innerText ||
            el.placeholder ||
            el.title ||
            el.name ||
            el.id ||
            ""
        ).replace(/\s+/g, " ").trim().slice(0, 80);
    }

    function siblingPosition(el) {
        if (!el || !el.parentElement) return 0;
        const siblings = Array.from(el.parentElement.children).filter(child => child.tagName === el.tagName);
        if (siblings.length <= 1) return 0;
        return siblings.indexOf(el) + 1;
    }

    function postEvent(payload) {
        try {
            window.webkit?.messageHandlers?.jarvisEvent?.postMessage(payload);
        } catch (_) {}
    }

    function recordUserInteraction(summary, changed, explicit, details) {
        const now = Date.now();
        if (!explicit && now - lastPostedAt < 90) return;
        lastPostedAt = now;
        userInteractionSeq += 1;
        userActionCountSinceAgent += 1;
        const cleanSummary = String(summary || "Interacted with app").replace(/\s+/g, " ").trim().slice(0, 180);
        lastUserAction = {
            seq: userInteractionSeq,
            summary: cleanSummary,
            changed: Boolean(changed),
            explicit: Boolean(explicit),
            timestamp: now
        };
        if (details !== undefined) lastUserAction.details = details;
        postEvent({
            type: explicit ? "turnReady" : "userActivity",
            seq: userInteractionSeq,
            summary: cleanSummary,
            changed: Boolean(changed),
            explicit: Boolean(explicit),
            actionCount: userActionCountSinceAgent,
            timestamp: now
        });
    }

    const interactiveMatch = 'button,a,input,select,textarea,[role="button"],[role="gridcell"],[role="radio"],[role="checkbox"],[role="tab"],[contenteditable="true"],canvas';

    document.addEventListener("click", event => {
        if (!event.isTrusted || agentActingDepth > 0) return;
        const rawTarget = event.target instanceof Element ? event.target : null;
        if (!rawTarget) return;
        const interactive = rawTarget.closest(interactiveMatch) || rawTarget;
        const isInteractive = Boolean(rawTarget.closest(interactiveMatch) || typeof interactive.onclick === "function");
        const beforeText = compactText(document.body?.innerText);
        const beforeLabel = elementLabel(interactive);
        const pos = siblingPosition(interactive);
        if (pendingInteractionTimer) clearTimeout(pendingInteractionTimer);
        pendingInteractionTimer = setTimeout(() => {
            pendingInteractionTimer = null;
            if (agentActingDepth > 0) return;
            const afterText = compactText(document.body?.innerText);
            const afterLabel = interactive.isConnected ? elementLabel(interactive) : "";
            const textChanged = afterText !== beforeText;
            const labelChanged = afterLabel !== beforeLabel;
            if (!textChanged && !labelChanged && !isInteractive) return;
            let summary;
            if (!beforeLabel && afterLabel) {
                summary = (pos > 0 ? `Tapped cell #${pos}` : "Tapped item") + ` (→ "${afterLabel}")`;
            } else if (beforeLabel && afterLabel && beforeLabel !== afterLabel) {
                summary = `Tapped "${beforeLabel}" (→ "${afterLabel}")`;
            } else if (beforeLabel) {
                const diff = textChanged ? diffWords(beforeText, afterText) : "";
                summary = diff ? `Clicked "${beforeLabel}" (${diff})` : `Clicked "${beforeLabel}"`;
            } else if (textChanged) {
                const diff = diffWords(beforeText, afterText);
                summary = pos > 0
                    ? `Tapped cell #${pos}` + (diff ? ` (${diff})` : "")
                    : (diff ? `Updated app (${diff})` : "Updated app");
            } else {
                summary = pos > 0 ? `Tapped item #${pos}` : `Tapped ${interactive.tagName.toLowerCase()}`;
            }
            recordUserInteraction(summary, textChanged || labelChanged, false);
        }, 90);
    }, true);

    document.addEventListener("change", event => {
        if (!event.isTrusted || agentActingDepth > 0) return;
        const el = event.target instanceof Element ? event.target : null;
        if (!el) return;
        const label = elementLabel(el);
        let valueSummary = "";
        if (el.matches("input[type=checkbox],input[type=radio]")) valueSummary = el.checked ? "checked" : "unchecked";
        else if ("value" in el && el.type !== "password") valueSummary = String(el.value || "").slice(0, 60);
        const summary = label
            ? `Changed "${label}"${valueSummary ? ` → "${valueSummary}"` : ""}`
            : `Updated input${valueSummary ? ` → "${valueSummary}"` : ""}`;
        recordUserInteraction(summary, true, false);
    }, true);

    document.addEventListener("submit", event => {
        if (!event.isTrusted || agentActingDepth > 0) return;
        recordUserInteraction("Submitted form", true, false);
    }, true);

    document.addEventListener("pointerup", event => {
        if (!event.isTrusted || agentActingDepth > 0) return;
        const el = event.target instanceof Element ? event.target : null;
        if (!el || el.tagName !== "CANVAS") return;
        recordUserInteraction("Interacted with canvas", true, false);
    }, true);

    // Optional turn-handoff API that turn-based games/apps can call when the human finishes a move.
    const jarvisTurn = Object.freeze({
        handOff(summary, details) {
            recordUserInteraction(summary || "Finished move", true, true, details);
        },
        endTurn(summary, details) {
            recordUserInteraction(summary || "Finished move", true, true, details);
        },
        notifyMove(summary, details) {
            recordUserInteraction(summary || "Finished move", true, true, details);
        },
        setActive(enabled) {
            postEvent({ type: "turnMode", enabled: Boolean(enabled), timestamp: Date.now() });
        }
    });
    Object.defineProperty(window, "jarvisTurn", {value:jarvisTurn});

    function isReadOnlyTool(name) {
        if (["jarvis_inspect", "jarvis_read_state", "jarvis_user_activity"].includes(name)) return true;
        return /^(get|read|list|inspect|check|status|state|board)(_|$)/i.test(name);
    }

    // Keep control references scoped to one inspection, so a replaced DOM node cannot be
    // mistaken for the control the agent saw before the page re-rendered.
    const targets = new Map();
    let inspection;
    const selector = 'button,input,select,textarea,[role="button"],[contenteditable="true"]';
    function usable(element) {
        return element.isConnected && element.matches(selector) && !element.matches(':disabled,[type="password" i],[type="file" i],[type="hidden" i]') &&
            !element.closest('[hidden],[inert],[aria-hidden="true"],[aria-disabled="true"]') && element.checkVisibility({visibilityProperty:true});
    }
    function resolve(id) {
        const element = targets.get(id);
        if (!element || !usable(element)) throw Error("The control changed. Inspect the app again.");
        return element;
    }

    function activitySnapshot() {
        return {
            userActedSinceLastAgentTool: userActionCountSinceAgent > 0,
            userActionCount: userActionCountSinceAgent,
            lastUserAction,
            elapsedSecondsSinceUserAction: lastUserAction ? Math.round((Date.now() - lastUserAction.timestamp) / 100) / 10 : null
        };
    }

    const idField = {type:"string", description:"Control id from the last inspection"};
    const keyField = {type:"string", description:"App-defined state key"};
    const tools = [
        {
            name:"jarvis_read_state", description:"Read one value from this app's persistent Jarvis state. Missing keys return null.",
            inputSchema:{type:"object", properties:{key:keyField}, required:["key"], additionalProperties:false},
            execute({key}) { return state.read(key); }
        },
        {
            name:"jarvis_save_state", description:"Save a JSON value under an app-defined key on this device and notify the running page.",
            inputSchema:{type:"object", properties:{key:keyField, value:{}}, required:["key","value"], additionalProperties:false},
            execute({key, value}) { state.write(key, value); return {saved:true}; }
        },
        {
            name:"jarvis_user_activity", description:"Check whether the user has interacted with the app (for example, made a move) since your last action, and see a summary of their latest action.",
            inputSchema:{type:"object", additionalProperties:false},
            execute() { return activitySnapshot(); }
        },
        {
            name:"jarvis_inspect", description:"Read visible app text, recent user interaction status, and discover interactive controls.",
            inputSchema:{type:"object", additionalProperties:false},
            execute() {
                targets.clear();
                inspection = crypto.randomUUID();
                const controls = [];
                for (const element of document.querySelectorAll(selector)) {
                    if (!usable(element)) continue;
                    const id = inspection + "-" + controls.length;
                    targets.set(id, element);
                    const label = element.getAttribute("aria-label") || element.labels?.[0]?.innerText || element.innerText || element.placeholder || element.title || element.name || element.id;
                    const control = {id, label:(label || "").trim().slice(0,160), type:element.type || element.tagName.toLowerCase()};
                    if (element.matches("input,textarea,select")) control.value = String(element.value).slice(0,256);
                    if (element.matches("input[type=checkbox],input[type=radio]")) control.checked = element.checked;
                    controls.push(control);
                    if (controls.length >= 100) break;
                }
                return {text:(document.body?.innerText || "").slice(0,3000), controls, activity:activitySnapshot()};
            }
        },
        {
            name:"jarvis_activate", description:"Activate a visible control through the app's click handler.",
            inputSchema:{type:"object", properties:{id:idField}, required:["id"], additionalProperties:false},
            execute({id}) { resolve(id).click(); return {activated:true}; }
        },
        {
            name:"jarvis_fill", description:"Edit a visible field and notify the app. Activate its save or submit control if required.",
            inputSchema:{type:"object", properties:{id:idField, value:{type:"string"}}, required:["id","value"], additionalProperties:false},
            execute({id, value}) {
                const el = resolve(id);
                if (el.readOnly) throw Error("Read-only field");
                if (el.isContentEditable) el.textContent = value;
                else if (el.matches("textarea,select,input") && !["button","reset","submit","image","radio","checkbox"].includes(el.type)) el.value = value;
                else throw Error("Control is not editable");
                el.dispatchEvent(new Event("input", {bubbles:true}));
                el.dispatchEvent(new Event("change", {bubbles:true}));
                return {filled:true};
            }
        }
    ];
    const context = document.modelContext;
    const ready = Promise.all(tools.map(tool => context.registerTool(tool)));
    Object.defineProperty(window, "__jarvisWebTools", {value:async (name, args) => {
        const abort = new AbortController();
        async function invoke() {
            await ready;
            const available = (await context.getTools()).filter(tool => tool.source === window);
            if (name === null) return available.map(({name, description, inputSchema}) => ({name, description, inputSchema}));
            const tool = available.find(tool => tool.name === name);
            if (!tool) throw Error("Unknown app tool: " + name);
            abort.signal.throwIfAborted();
            if (hasNativeContext) validate(args, tool.inputSchema);
            agentActingDepth += 1;
            try {
                const result = await context.executeTool(tool, args, {signal:abort.signal});
                if (!isReadOnlyTool(name)) {
                    userActionCountSinceAgent = 0;
                    lastAgentToolAt = Date.now();
                }
                return typeof result === "string" ? JSON.parse(result) : result;
            } finally {
                setTimeout(() => { agentActingDepth = Math.max(0, agentActingDepth - 1); }, 120);
            }
        }
        let timer;
        try {
            return await Promise.race([
                invoke(),
                new Promise((_, reject) => { timer = setTimeout(() => {
                    abort.abort();
                    reject(Error("App tool timed out. Inspect current state before retrying."));
                }, 10000); })
            ]);
        } finally { clearTimeout(timer); }
    }});
})();
