"use strict";

// No host list, persistent tab state, external messages, network or storage.
// Two Safari windows may both have an active tab. Only the last tab the
// user chose may receive captions. Never forward a late reply to an old tab.
let selectedTab;
browser.action.onClicked.addListener(async tab => {
    if (!Number.isInteger(tab.id)) return;
    selectedTab = tab.id;
    try {
        await browser.scripting.executeScript({ target: {tabId: tab.id}, files: ["overlay.js"] });
    } catch {
        // Restricted pages do not admit scripts. No retries or wider host permissions.
    }
});

browser.runtime.onMessage.addListener((message, sender) => {
    if (message?.action !== "current" || !Number.isInteger(sender.tab?.id) ||
        sender.frameId > 0 || sender.tab.active === false ||
        (sender.id && sender.id !== browser.runtime.id)) return;
    const id = sender.tab.id;
    // A nonpersistent background can be unloaded during the handoff to the
    // host app. Only an already injected top-level document can resume.
    selectedTab ??= id;
    if (id !== selectedTab) return Promise.resolve({revoked:true});
    return browser.runtime.sendNativeMessage("com.livesub.local.ios", {action: "current"})
        .then(reply => id === selectedTab ? reply : {revoked:true});
});
