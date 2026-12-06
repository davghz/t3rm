// These component names and dimensions belong to the 2.1.112 JavaScript bundle.
const { createHash } = require("node:crypto");
const { registerHooks } = require("node:module");

function fitOnboarding(source) {
    const digest = createHash("sha256").update(source).digest("hex");
    if (digest !== "bc3358282800e3e99daa8e71ac5b7b1566bd0d7ca7eb94f714a7859365d3163f") return source;

    // Use the app's terminal-size context so a keyboard or rotation updates the layout.
    const welcome = `function Cm6() {
        const { columns, rows } = s1();
        const element = J7.default.createElement;
        if (columns >= lt8 && rows >= 36) return element(fullWelcome);
        if (rows < 8) return null;
        const title = element(T, {color: "claude"}, "Welcome to Claude Code",
            element(T, {dimColor: true}, " v2.1.112"));
        if (rows < 30) return title;
        Wr8();
        return element(u, {flexDirection: "column"}, title, element(sP6));
    }
    function fullWelcome(){`;
    // Keep theme previews out of shell history. Sign-in uses the primary screen
    // so long login URLs remain available to copy.
    const pickerContainer = `D3.default.createElement(
        ["preflight", "theme"].includes(Z?.id) ? (EO5(), $W7) : u,
        ["preflight", "theme"].includes(Z?.id) ? {mouseTracking: false} : {flexDirection: "column"},
        D3.default.createElement(Cm6,null)`;
    // Keep the options at the same position in React's tree across a resize.
    // Remounting the list would reset the highlighted option to the saved theme.
    const pickerLayout = `let _6 = o;
        if (j) {
            const element = e5.createElement;
            const short = availableRows < 20;
            const visible = short ? Math.max(1, Math.min(F.length, availableRows - 6)) : F.length;
            const instructions = short ? element(T, {bold: true}, "Choose a theme") : n;
            const options = e5.cloneElement(e, {visibleOptionCount: visible});
            const menu = element(u, {flexDirection: "column", gap: short ? 0 : 1},
                short ? null : U, instructions, options);
            const preview = availableRows < 26 ? H6 : q6;
            _6 = element(u, {flexDirection: "column", gap: 1}, menu, short ? null : preview);
        }
        if(!j)`;
    return source.toString()
        .replace("function Cm6(){", welcome)
        // Ink gives its alternate frame one virtual cursor row. A primary frame
        // with that height triggers a screen clear as soon as the picker closes.
        .replace("else this.repaint()}get isAltScreenActive",
            "else {this.repaint();this.frontFrame.viewport.height=this.backFrame.viewport.height=this.terminalRows}}get isAltScreenActive")
        .replace('D3.default.createElement(u,{flexDirection:"column"},D3.default.createElement(Cm6,null)', pickerContainer)
        .replace("{columns:D}=s1(),Z;", "{columns:D,rows:availableRows}=s1(),Z;")
        .replace("let _6=o;if(!j)", pickerLayout);
}

const usesLoadHook = Boolean(process.stdin.isTTY && process.stdout.isTTY && typeof registerHooks === "function");
module.exports = { fitOnboarding, usesLoadHook };

// The login profile adds this preload for one command. Keep other Node options
// intact for Claude's children. Embedded launchers import this module directly.
if (module.isPreloading) {
    const prefix = /^--require="[^"]*\/compact-welcome\.cjs"(?: |$)/.exec(process.env.NODE_OPTIONS ?? "");
    if (prefix) {
        const previous = process.env.NODE_OPTIONS.slice(prefix[0].length);
        if (previous) process.env.NODE_OPTIONS = previous;
        else delete process.env.NODE_OPTIONS;
    }
}

if (usesLoadHook) {
    registerHooks({
        load(url, context, nextLoad) {
            const result = nextLoad(url, context);
            if (result.format !== "module" || !url.endsWith("/cli.js") || !result.source) return result;
            return { ...result, source: fitOnboarding(result.source) };
        }
    });
}
