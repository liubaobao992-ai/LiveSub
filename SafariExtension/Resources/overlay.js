(() => {
    "use strict";
    // Extension isolated world only. A second toolbar tap removes this instance.
    const key = Symbol.for("com.livesub.local.ios.overlay");
    if (globalThis[key]) { globalThis[key](); return; }

    const host = document.createElement("div");
    host.setAttribute("lang","zh-Hans");
    const shadow = host.attachShadow({mode: "closed"});
    const stack = document.createElement("div");
    const primary = document.createElement("div");
    const secondary = document.createElement("div");
    stack.append(primary, secondary);
    shadow.append(stack);
    host.setAttribute("aria-hidden", "true");
    const css = (el, style) => {
        for (const [name, value] of Object.entries(style)) el.style.setProperty(name, value, "important");
    };
    css(host, {all: "initial", position: "fixed", display: "block", "z-index": "2147483647",
        background: "transparent", overflow: "hidden", "pointer-events": "none",
        "user-select": "none", "-webkit-user-select": "none", contain: "strict"});
    css(stack, {position:"absolute", left:"4%", width:"92%", color:"white", "text-align":"center",
        "font-family":"-apple-system, system-ui, sans-serif", "line-height":"1.25", "text-wrap":"balance",
        "overflow-wrap":"anywhere", "paint-order":"stroke fill", "-webkit-text-fill-color":"white",
        "-webkit-text-stroke":"0.10em black", "pointer-events":"none"});
    for (const line of [primary, secondary]) {
        css(line, {"font-weight": line === primary ? "650" : "500", "-webkit-text-stroke":"0.10em black",
            "paint-order":"stroke fill", "pointer-events":"none"});
    }
    css(secondary, {"margin-top":"0.12em"});
    document.documentElement.append(host);

    let stopped = false, ending = false, top = true, session = null, next, gesture, video;
    let scale = 1, unavailableSince = null, hintUntil = 0;
    let epoch = 0, latestID = 0, blockedID = 0, resumedAt = null, failures = 0;
    let geometry = "", rawPrimary = "", rawSecondary = "", style = "outline";
    let generation = 0;
    const palette = new Map([
        ["outline", ["transparent", "white", true]],
        ["translucent", ["rgba(41,41,41,0.6)", "white", false]],
        ["gray", ["rgb(214,214,214)", "white", true]],
        ["dark", ["rgb(17,17,17)", "white", false]],
        ["light", ["rgb(242,242,242)", "black", false]]
    ]);
    function schedule(ms) {
        clearTimeout(next);
        if (!stopped && !suspended && !ending) next = setTimeout(pull, ms);
    }
    const pollingMS = 150;
    const listeners = new AbortController();
    const on = (target, name, fn) => target.addEventListener(name, fn,
        {capture:true, passive:true, signal:listeners.signal});
    const clear = () => {
        rawPrimary = rawSecondary = "";
        primary.textContent = secondary.textContent = "";
        for (const line of [primary, secondary]) css(line, {padding:"0", background:"transparent"});
        geometry = "";
    };
    function boundary() {
        // Discard outstanding responses and any earlier native caption.
        // Keep only sequence counters, never a previous sentence or media URL.
        ++epoch;
        blockedID = Math.max(blockedID, latestID);
        resumedAt = performance.now();
        hintUntil = 0;
        clear();
    }
    function stop() {
        stopped = true;
        clearTimeout(next);
        ++generation;
        listeners.abort();
        cancelAnimationFrame(layoutTask);
        dismissPanel();
        clear();
        host.remove();
        delete globalThis[key];
    }
    globalThis[key] = stop;

    // UI for the explicit toolbar action. No website data, URLs or subtitles
    // leave the extension world. Only a user gesture can open the host app.
    const panel = document.createElement("div");
    css(panel, {position:"absolute", top:"max(12px, env(safe-area-inset-top,0px))", left:"50%",
        transform:"translateX(-50%)", width:"min(92%, 368px)", "box-sizing":"border-box",
        background:"#f5f5f7", color:"#1c1c1e", padding:"12px 14px", "border-radius":"16px",
        "box-shadow":"0 3px 24px #0003", font:"500 15px/1.4 -apple-system,system-ui,sans-serif",
        "text-align":"center", "pointer-events":"auto", "overflow-y":"auto", "max-height":"85%"});
    let prompt = "", pageMode = false, opening = false, waitingSince = 0;
    let firstPlay = true, layoutTask = 0;
    const hostViewport = () => {
        const v = window.visualViewport;
        return {left:v?.offsetLeft || 0, top:v?.offsetTop || 0,
            width:v?.width || innerWidth, height:v?.height || innerHeight};
    };
    function setFrame(box) {
        css(host, {left:box.left+"px", top:box.top+"px", width:box.width+"px", height:box.height+"px"});
    }
    function dismissPanel() {
        if (!prompt) return;
        panel.replaceChildren();
        panel.remove();
        host.setAttribute("aria-hidden","true");
        prompt = "";
        geometry = "";
    }
    function showPanel(message, action) {
        if (stopped) return;
        clear();
        setFrame(hostViewport());
        if (prompt === message) return;
        prompt = message;
        host.removeAttribute("aria-hidden");
        const label = document.createElement("div");
        label.setAttribute("role","status");
        label.style.textWrap = "balance";
        label.textContent = message;
        panel.replaceChildren(label);
        if (action) {
            const link = document.createElement(action === "launch" ? "a" : "button");
            css(link, {display:"block", "box-sizing":"border-box", width:"100%", "min-height":"44px",
                margin:"10px 0 0", padding:"11px 10px", background:"#0754bd", color:"white",
                "border-radius":"12px", border:"none", "text-decoration":"none", "text-align":"center",
                font:"600 16px/22px -apple-system,system-ui,sans-serif", cursor:"pointer"});
            if (action === "launch") {
                link.textContent = "打开随声字幕";
                link.href = "livesub-cn://safari";
                link.addEventListener("click", () => { opening = true; });
            } else {
                link.type = "button";
                link.textContent = "在本页显示字幕";
                link.addEventListener("click", () => {
                    pageMode = true;
                    dismissPanel();
                    boundary();
                    hintUntil = Date.now() + 1800;
                });
            }
            panel.append(link);
        }
        shadow.append(panel);
    }
    const fullscreen = () => document.fullscreenElement || document.webkitFullscreenElement;
    const playing = v => !!v && !v.paused && !v.ended && !v.seeking;
    function visibleRect(candidate) {
        const rect = candidate.getBoundingClientRect();
        if (rect.width < 110 || rect.height < 72) return null;
        const style = getComputedStyle(candidate);
        if (style.visibility !== "visible" || !Number(style.opacity)) return null;
        const vp = hostViewport();
        let left = Math.max(vp.left,rect.left), y = Math.max(vp.top,rect.top);
        let right = Math.min(vp.left+vp.width,rect.right), bottom = Math.min(vp.top+vp.height,rect.bottom);
        if (style.objectFit === "contain" && candidate.videoWidth && candidate.videoHeight &&
            style.objectPosition === "50% 50%") {
            const fit = Math.min(rect.width/candidate.videoWidth,rect.height/candidate.videoHeight);
            const dx = (rect.width-candidate.videoWidth*fit)/2, dy = (rect.height-candidate.videoHeight*fit)/2;
            left = Math.max(left,rect.left+dx); y = Math.max(y,rect.top+dy);
            right = Math.min(right,rect.right-dx); bottom = Math.min(bottom,rect.bottom-dy);
        }
        for (let p=candidate.parentElement; p && p!==document.documentElement; p=p.parentElement) {
            const s=getComputedStyle(p);
            if (!Number(s.opacity) || s.visibility !== "visible") return null;
            if (s.overflowX === "visible" && s.overflowY === "visible") continue;
            const r=p.getBoundingClientRect();
            if (s.overflowX !== "visible") { left=Math.max(left,r.left); right=Math.min(right,r.right); }
            if (s.overflowY !== "visible") { y=Math.max(y,r.top); bottom=Math.min(bottom,r.bottom); }
        }
        if (right-left < 110 || bottom-y < 72) return null;
        return {left,top:y,width:right-left,height:bottom-y};
    }
    function frame() {
        let area = 0, best = null, priority = -1;
        const full = fullscreen();
        for (const candidate of document.querySelectorAll("video")) {
            if (full && !full.contains(candidate)) continue;
            if (candidate.webkitDisplayingFullscreen || candidate.webkitPresentationMode === "picture-in-picture") continue;
            const rect = visibleRect(candidate);
            if (!rect) continue;
            const rank = !playing(candidate) ? 0 : (candidate.muted || candidate.volume===0 ? 1 : 2);
            const weight = rect.width*rect.height*(candidate===video ? 1.08 : 1);
            if (rank > priority || (rank === priority && weight > area)) {
                best = candidate; area = weight; priority = rank;
            }
        }
        return best;
    }
    function mount() {
        const full = fullscreen();
        const parent = full && !full.matches("video,iframe") ? full : document.documentElement;
        if (host.parentNode !== parent) { parent.append(host); geometry=""; }
    }
    function position() {
        if (stopped) return;
        mount();
        if (prompt) { setFrame(hostViewport()); return; }
        const rect = pageMode || !video ? hostViewport() : visibleRect(video);
        if (!rect) { clear(); return; }
        const {left,top:y,width:w,height:h} = rect;
        const nextGeometry = [left,y,w,h,top,scale,style].join();
        if (geometry === nextGeometry) return;
        geometry = nextGeometry;
        setFrame(rect);
        const padding = Math.round(Math.max(6, Math.min(h*0.09, 42)))+"px";
        css(stack, {top:top ? padding : "auto", bottom:top ? "auto" : padding});
        // Reflow only on a true source/geometry change, always from uncut text.
        primary.textContent = rawPrimary;
        secondary.textContent = rawSecondary;
        const [background, color, outlined] = palette.get(style);
        for (const line of [primary, secondary]) {
            css(line, {width:"fit-content", "max-width":"100%", "box-sizing":"border-box",
                "margin-inline":"auto", "border-radius":"0.4em", background, color,
                padding:line.textContent && style!=="outline" ? "0.08em 0.38em" : "0",
                "-webkit-text-fill-color":color, "-webkit-text-stroke":outlined ? "0.10em black" : "0",
                "pointer-events":"none"});
        }
        secondary.style.display = "";
        let px = Math.round(Math.min(36, Math.max(18, w*0.055))*scale);
        do {
            primary.style.fontSize = px+"px";
            secondary.style.fontSize = Math.max(12, Math.round(px*0.74))+"px";
            px--;
        } while (px >= 14 && stack.offsetHeight > h*0.48);
        if (stack.offsetHeight > h*0.64) secondary.style.display = "none";
        const maxHeight = Math.floor(h*0.78);
        if (stack.offsetHeight > maxHeight) {
            const chars = Array.from(primary.textContent);
            while (chars.length && stack.offsetHeight > maxHeight) {
                chars.splice(0, Math.max(1, Math.floor(chars.length/8)));
                primary.textContent = "…" + chars.join("");
            }
        }
    }
    function relayout() {
        if (stopped || layoutTask) return;
        layoutTask = requestAnimationFrame(() => { layoutTask=0; position(); });
    }
    function notice(text) {
        if (stopped || ending) return;
        ending = true;
        dismissPanel();
        ++generation;
        clear();
        video = frame();
        rawPrimary = text;
        scale = 0.9;
        position();
        next = setTimeout(stop, 3200);
    }
    on(window, "pagehide", stop);
    let suspended = document.hidden, launchWindow = Date.now() + 8000;
    on(document, "visibilitychange", () => {
        if (document.hidden) {
            // Only the user's explicit handoff to the native app may leave
            // the unconnected setup screen alive. Never retain any text.
            if (suspended) return;
            if (!opening || session) { stop(); return; }
            suspended = true;
            ++generation;
            ++epoch;
            launchWindow = Date.now()+120000;
            clearTimeout(next); clear(); dismissPanel();
        } else if (suspended) {
            if (Date.now()>launchWindow) { stop(); return; }
            suspended = opening = false;
            boundary();
            schedule(50);
        }
    });
    for (const name of ["pause", "ended", "emptied", "loadstart", "seeking", "seeked", "webkitbeginfullscreen"]) {
        on(document, name, event => { if (event.target === video && !ending && !firstPlay) boundary(); });
    }
    on(document, "play", event => {
        if (ending || pageMode) return;
        if (event.target === video || (firstPlay && event.target === frame())) {
            video = event.target;
            boundary();
        }
    });
    for (const name of ["fullscreenchange","webkitfullscreenchange","webkitendfullscreen"]) on(document,name,relayout);
    for (const target of [window,window.visualViewport]) {
        if (!target) continue;
        on(target,"resize",relayout);
        on(target,"scroll",relayout);
    }
    on(window, "touchcancel", () => { gesture=null; });
    on(window, "touchstart", event => {
        const p = event.touches[0], rect = stack.getBoundingClientRect();
        gesture = p && p.clientY > rect.top - 12 && p.clientY < rect.bottom + 12 &&
            p.clientX >= rect.left && p.clientX <= rect.right ? p.clientY : null;
    });
    on(window, "touchend", event => {
        const p = event.changedTouches[0];
        if (p && gesture != null && Math.abs(p.clientY-gesture) > 28) {
            top = p.clientY < gesture;
            position();
        }
        gesture = null;
    });

    function setup(timedOut = false) {
        // A stale ticket after a force quit must not leave the page stranded.
        // Only the explicitly activated document can wait for the handoff.
        waitingSince ||= Date.now();
        if (Date.now()-waitingSince>120000) { stop(); return; }
        showPanel(timedOut ? "连接超时。请打开随声字幕，点“开始字幕”后回到本页。"
            : "点“开始字幕”并共享整个屏幕，再回到本页。","launch");
        schedule(900);
    }
    function retry() {
        if (++failures >= 3) {
            if (session) notice("连接超时，请重新开启随声字幕");
            else setup(true);
            return;
        }
        schedule(pollingMS * failures);
    }
    async function pull() {
        if (stopped || ending || suspended) return;
        if (document.hidden) { stop(); return; }
        mount();
        const target = frame();
        if ((target !== video && !firstPlay) || (firstPlay && playing(target) &&
            (!playing(video) || resumedAt === null))) boundary();
        video = target;
        if (playing(video)) pageMode = false;
        if (session && !pageMode && !playing(video) && !firstPlay) {
            clear();
            if (!video) {
                unavailableSince ??= Date.now();
                if (Date.now()-unavailableSince > 2200) showPanel("请回到网页内播放。找不到播放器时，也可直接在本页显示。", "page");
            } else { unavailableSince = null; dismissPanel(); }
            schedule(320);
            return;
        }
        if (!session && !prompt) showPanel("正在连接随声字幕…");
        const sentEpoch = epoch, owner = generation;
        let reply, deadline;
        try {
            reply = await Promise.race([
                browser.runtime.sendMessage({action: "current"}),
                new Promise(resolve => { deadline = setTimeout(() => resolve({retry:true}), 1250); })
            ]);
        } catch { reply = {retry:true}; }
        clearTimeout(deadline);
        // An older handoff must never cancel a new timeout, accept a stale
        // session, or seed a second polling loop after visibility resumes.
        if (owner !== generation || stopped || ending || suspended) return;
        if (document.hidden) { stop(); return; }
        if (reply?.revoked === true || (session && reply?.active === false)) { stop(); return; }
        if (sentEpoch !== epoch) { schedule(pollingMS); return; }
        if (reply?.retry === true && reply.active !== false) { retry(); return; }
        if (reply?.active !== true || typeof reply.session !== "string" || !reply.session) {
            if (session) { stop(); return; }
            setup();
            return;
        }
        if (session && session !== reply.session) { stop(); return; }
        failures = 0;
        session = reply.session;
        opening = false;
        if (!pageMode && !playing(video)) {
            if (firstPlay) {
                if (Number.isSafeInteger(reply.captionID)) blockedID = Math.max(blockedID, reply.captionID);
                showPanel("已连接，等待网页播放视频。嵌入式播放器可直接在本页显示。","page");
            }
            schedule(650);
            return;
        }
        if (!pageMode && video !== frame()) {
            clear();
            schedule(pollingMS);
            return;
        }
        if (firstPlay) hintUntil = Date.now() + 1500;
        firstPlay = false;
        unavailableSince = null;
        dismissPanel();
        const id = reply.captionID;
        if (!Number.isSafeInteger(id) || id < 0 || !Number.isFinite(reply.captionAgeMS) ||
            reply.captionAgeMS < 0) { stop(); return; }
        const old = resumedAt !== null && id !== 0 && (id <= blockedID ||
            reply.captionAgeMS > performance.now() - resumedAt);
        if (old) blockedID = Math.max(blockedID, id);
        if (id >= latestID && !old) {
            latestID = id;
            const text = v => typeof v === "string" ? v : "";
            const first = text(reply.primary), second = text(reply.secondary);
            if (first || second) hintUntil = 0;
            const label = first || (Date.now() < hintUntil ? "已连接 · 等待对白" : "");
            style = palette.has(reply.style) ? reply.style : "outline";
            if (rawPrimary !== label || rawSecondary !== second) {
                rawPrimary = label;
                rawSecondary = second;
                geometry = "";
            }
            scale = Math.max(0.8, Math.min(1.4, Number(reply.scale) || 1));
            position();
        } else if (old && latestID <= blockedID) clear();
        schedule(pollingMS);
    }
    pull();
})();
