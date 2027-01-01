import Foundation
import CryptoKit

extension RemoteControlServer {
    /// Sorted keys: the same list encodes to the same bytes, so its entity tag holds between reads.
    static var stableEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }

    static let webAppRevision = SHA256.hash(data: Data((webAppTemplate + autonomyWebStyles + autonomyWebScript + harnessWebStyles + harnessWebScript + webAppSettingsStyles + webAppSettingsScript + connectorWebScript).utf8))
        .map { String(format: "%02x", $0) }.joined()
    static let webApp = applyingSettingsWebAssets(applyingHarnessWebAssets(applyingAutonomyWebAssets(webAppTemplate)))
        .replacingOccurrences(of: "__CONNECTOR_SCRIPT__", with: connectorWebScript)
        .replacingOccurrences(of: "__CANTRIP_UI_REVISION__", with: webAppRevision)
        .replacingOccurrences(of: "__PRIVATE_OPENAI_LABEL__", with: PrivateLocalAPI.openAI.pickerLabel)
    static let webAppTemplate = """
    <!doctype html>
    <html lang="en" data-cantrip-connected="false"><head>
    <meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <meta name="color-scheme" content="dark light"><title>Cantrip Remote</title>
    <style>
    :root{color-scheme:light dark;--chrome:rgba(240,240,242,.72);--surface:rgba(0,0,0,.045);--surface-2:rgba(0,0,0,.075);--line:rgba(0,0,0,.12);--text:rgba(20,20,24,.92);--secondary:rgba(20,20,24,.62);--tertiary:rgba(20,20,24,.42);--accent:#4169d8;--green:#28a745;--orange:#d97900;--red:#dc3545;--waiting:#4338ca;--thread-line:rgba(20,20,24,.32);--thread-gray:#e9e9eb;--thread-scrim:rgba(255,255,255,.42)}
    @media(prefers-color-scheme:dark){:root{--chrome:rgba(44,45,50,.72);--surface:rgba(255,255,255,.045);--surface-2:rgba(255,255,255,.09);--line:rgba(255,255,255,.11);--text:rgba(255,255,255,.92);--secondary:rgba(255,255,255,.62);--tertiary:rgba(255,255,255,.38);--accent:#6b8cff;--green:#35c759;--orange:#ff9f0a;--red:#ff453a;--waiting:#a5b4fc;--thread-line:rgba(255,255,255,.36);--thread-gray:#2c2c30;--thread-scrim:rgba(0,0,0,.42)}}
    *{box-sizing:border-box}html,body{min-height:100%;background:transparent}body{margin:0;color:var(--text);font:14px -apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif;-webkit-font-smoothing:antialiased}
    button,select,input,textarea{font:inherit;color:inherit}button{cursor:pointer}.hidden{display:none!important}.grow{flex:1;min-width:0}.muted{color:var(--secondary);font-size:12px}
    #app{min-height:100vh}.workspace{position:sticky;top:0;z-index:4;background:var(--chrome);border-bottom:1px solid var(--line);backdrop-filter:blur(18px);-webkit-backdrop-filter:blur(18px)}
    .prompt-row{display:flex;align-items:center;gap:10px;padding:14px 16px 2px}.prompt-row input{flex:1;min-width:0;height:28px;padding:0;border:0;outline:0;background:transparent;font-size:20px;font-weight:300;line-height:28px}.prompt-row input::placeholder{color:var(--tertiary)}
    .tools{display:flex;align-items:center;gap:8px;min-height:32px;padding:2px 14px 8px}.tools-spacer{flex:1;min-width:8px}#homeStartFresh{white-space:nowrap}.connection{display:flex;align-items:center;gap:5px;color:var(--tertiary);font-size:11px}.connection-dot{width:6px;height:6px;border-radius:50%;background:var(--tertiary)}[data-cantrip-connected=true] .connection-dot{background:var(--green)}
    .fallback-list{display:grid;gap:4px;margin:6px 0;padding-left:22px}.fallback-list li{display:flex;flex-wrap:wrap;align-items:center;gap:6px}.fallback-list li:has(select) span{flex-basis:100%}.fallback-list select{flex:1 1 120px;width:auto;min-width:0;min-height:32px}.fallback-list li span{flex:1;min-width:0;overflow-wrap:anywhere}.fallback-list .control{min-width:32px;min-height:32px}
    .control{min-height:27px;padding:4px 9px;border:1px solid var(--line);border-radius:7px;background:var(--surface)}.control:hover{background:var(--surface-2)}.control.primary{border-color:var(--accent);background:var(--accent);color:white}.control:disabled{opacity:.45;cursor:default}.quiet{border:0;background:transparent;color:var(--secondary);font-size:12px}.quiet:hover{background:var(--surface)}
    .round{display:grid;place-items:center;flex:none;width:27px;height:27px;padding:0;border:0;border-radius:50%;background:var(--surface-2);font-size:17px;font-weight:600;line-height:1}.round:hover{filter:brightness(1.12)}.round.primary{background:var(--accent);color:white}.round.danger{color:var(--red);font-size:12px}
    #sessions{display:flex;gap:5px;min-width:0;overflow-x:auto;scrollbar-width:none}#sessions::-webkit-scrollbar{display:none}.session-tab{display:flex;align-items:center;flex:none;max-width:210px;border-radius:999px;color:var(--secondary)}.session-tab:hover{background:var(--surface);color:var(--text)}.session-tab.active{background:var(--surface-2);color:var(--text)}.session-select{min-width:0;max-width:180px;padding:4px 4px 4px 9px;border:0;background:transparent;color:inherit;font-size:12px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.session-close{display:grid;place-items:center;flex:none;width:22px;height:22px;padding:0 3px 1px 0;border:0;border-radius:50%;background:transparent;color:var(--tertiary);font-size:15px;line-height:1;opacity:.45}.session-tab:hover .session-close,.session-tab.active .session-close,.session-close:focus-visible{opacity:1}.session-close:hover{color:var(--red)}
    select{height:27px;max-width:90px;padding:0 5px;border:0;border-radius:6px;outline:0;background:transparent;color:var(--secondary);font-size:12px}select:hover,select:focus{background:var(--surface)}
    #messages{width:100%;min-height:calc(100vh - 88px);margin:0;padding:16px;display:flex;flex-direction:column;gap:12px}
    .message{width:100%;overflow-wrap:anywhere}.message.user{color:var(--secondary);font-size:13px;font-weight:600;line-height:1.4}.message.assistant{color:var(--text);line-height:1.5}.message.error{color:var(--orange);padding-left:21px;position:relative}.message.handoff{color:var(--text);line-height:1.45}.message.error:before{content:"!";position:absolute;left:3px;font-weight:800}.author{display:block;margin-bottom:5px;color:var(--tertiary);font-size:11px;font-weight:600}.author.consolidated{color:var(--accent)}.turn-end{margin:4px 0;color:var(--secondary);font-size:12px;font-weight:600}
    .browser-card{margin:0;width:100%;max-width:520px;display:flex;flex-direction:column;gap:5px}.browser-card button{padding:0;border:1px solid var(--line);border-radius:12px;overflow:hidden;background:#111;cursor:zoom-in;position:relative;aspect-ratio:16/10;display:block;width:100%}
    .browser-card img{display:block;width:100%;height:100%;object-fit:contain}.browser-card .browser-badge{position:absolute;left:8px;top:8px;background:rgba(0,0,0,.65);color:#fff;font-size:11px;font-weight:600;padding:2px 7px;border-radius:999px}
    .browser-card .browser-badge.live::before{content:"";display:inline-block;width:6px;height:6px;border-radius:50%;background:#ff453a;margin-right:5px;vertical-align:1px}.browser-card figcaption{color:var(--tertiary);font-size:11px;font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .browser-card .browser-empty{color:#bbb;font-size:12px;display:flex;align-items:center;justify-content:center;height:100%}
    #browserViewer{width:min(96vw,1700px);max-width:none;height:94vh;max-height:none;padding:10px;display:none;flex-direction:column;gap:8px}#browserViewer[open]{display:flex}#browserViewerImage{flex:1;min-height:0;width:100%;object-fit:contain;background:#111;border-radius:8px}
    #browserViewer .browser-top{display:flex;gap:8px;align-items:center}#browserViewerTitle{flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-size:13px}
    .mcp-app{margin:0;width:100%;display:flex;flex-direction:column;gap:5px}.mcp-app figcaption{color:var(--tertiary);font-size:11px;font-weight:600}.mcp-app iframe{display:block;width:100%;border:0;border-radius:10px;background:transparent}.mcp-app-status{color:var(--secondary);font-size:12px}.mcp-app-link{align-self:flex-start;color:var(--accent);font-size:11px}
    .prose p{margin:0 0 8px}.prose p:last-child{margin-bottom:0}.prose h1,.prose h2,.prose h3{margin:12px 0 6px;line-height:1.25}.prose h1:first-child,.prose h2:first-child,.prose h3:first-child{margin-top:0}.prose h1{font-size:17px}.prose h2{font-size:15px}.prose h3{font-size:13.5px}.prose ul,.prose ol{margin:4px 0 8px;padding-left:22px}.prose li{margin:3px 0}.prose blockquote{margin:7px 0;padding-left:10px;border-left:3px solid rgba(107,140,255,.55);color:var(--secondary)}.prose a{color:var(--accent);text-decoration:none}.prose a:hover{text-decoration:underline}.prose code{padding:1px 4px;border-radius:4px;background:var(--surface-2);font:12px ui-monospace,SFMono-Regular,Menlo,monospace}.prose pre{margin:8px 0;padding:8px;border:0;border-radius:6px;background:var(--surface-2);overflow:auto}.prose pre code{padding:0;background:transparent;white-space:pre}.prose hr{margin:10px 0;border:0;border-top:1px solid var(--line)}.prose table{display:block;width:max-content;max-width:100%;margin:8px 0;border-collapse:collapse;border-radius:8px;background:var(--surface);overflow-x:auto;font-size:13px}.prose th,.prose td{padding:6px 10px;border:0;text-align:left;vertical-align:top}.prose th{font-weight:600;border-bottom:1px solid var(--line)}.prose img{display:block;max-width:min(100%,440px);max-height:280px;margin:8px 0;border-radius:8px;object-fit:contain}
    .mac-image{display:block;max-width:min(100%,600px);margin:8px 0;padding:0;border:1px solid var(--line);border-radius:8px;background:var(--surface);overflow:hidden;color:var(--secondary);text-align:left;cursor:zoom-in}.mac-image:focus-visible{outline:2px solid var(--accent);outline-offset:2px}.mac-image.failed{cursor:pointer}.preview-link{display:inline;margin:0;padding:0;border:0;border-radius:0;background:none;color:var(--accent);font:inherit;text-align:inherit;cursor:zoom-in}.preview-link:hover{text-decoration:underline}.preview-link:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
    .mac-image img,.prose .mac-image img{display:block;max-width:100%;max-height:360px;margin:0;border-radius:0;object-fit:contain}.mac-image-status{display:grid;place-items:center;width:min(100vw - 48px,360px);min-height:160px;padding:12px;font-size:12px;line-height:1.4}.mac-image.failed .mac-image-status{min-height:88px;place-items:center start}
    .mac-image-grid{display:flex;flex-wrap:wrap;gap:8px;margin-top:7px}.mac-image.attachment{width:88px;height:88px;margin:0}.mac-image.attachment img{width:100%;height:100%;max-height:none;object-fit:cover}.mac-image.attachment .mac-image-status{width:100%;height:100%;min-height:0;padding:4px;text-align:center;place-items:center}.image-unavailable{color:var(--secondary);font-style:italic}
    #imageViewer{position:fixed;inset:0;width:auto;height:auto;max-width:none;max-height:none;margin:0;padding:0;border:0;background:#000;color:#fff}#imageViewer[open]{display:grid;grid-template-columns:minmax(0,1fr);grid-template-rows:auto minmax(0,1fr)}#imageViewer::backdrop{background:#000}
    .viewer-bar{display:flex;align-items:center;gap:8px;padding:8px 12px;background:#161618;border-bottom:1px solid rgba(255,255,255,.14)}.viewer-bar strong{min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.viewer-bar .control{flex:none;min-height:44px;padding:4px 14px;white-space:nowrap;border-color:rgba(255,255,255,.28);background:rgba(255,255,255,.1);color:#fff}.viewer-bar .control:hover{background:rgba(255,255,255,.18)}
    #imageStage{display:flex;overflow:auto;overscroll-behavior:contain}#imageFull{display:block;margin:auto;max-width:100%;max-height:100%;object-fit:contain;cursor:zoom-in}#imageViewer.zoomed #imageFull{max-width:none;max-height:none;cursor:zoom-out}#imageStatus{margin:auto;padding:16px;text-align:center;line-height:1.45}#imageStatus:empty{display:none}
    details{min-width:0}summary{list-style:none;cursor:pointer}summary::-webkit-details-marker{display:none}.disclosure{margin-top:7px;color:var(--secondary)}.disclosure>summary{display:flex;align-items:center;gap:7px;width:max-content;max-width:100%;font-size:12px}.disclosure>summary:before{content:"›";width:12px;color:var(--tertiary);font-size:17px;line-height:12px;transition:transform .12s}.disclosure[open]>summary:before{transform:rotate(90deg)}.disclosure-body{margin:7px 0 2px 18px;padding-left:10px;border-left:2px solid rgba(107,140,255,.22)}.work-notes{margin:0 0 8px}.work-notes>summary{flex-wrap:wrap;width:auto}.work-latest{flex-basis:100%;padding-left:19px;color:var(--text);font-size:13px;overflow:hidden;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical}.work-notes[open] .work-latest{display:none}.work-notes-body{font-size:13px;color:var(--secondary)}.work-notes-body .prose,.work-notes-body p,.work-notes-body li{color:var(--secondary)}
    .subagents{display:grid;gap:6px;margin:8px 0}
    .fresh-start{display:flex;align-items:center;gap:10px;margin:2px 0;color:var(--secondary);font-size:12px;text-align:center;overflow-wrap:anywhere}.fresh-start:before,.fresh-start:after{content:"";flex:1 1 24px;border-top:1px solid var(--line)}
    .message-tools{display:flex;justify-content:flex-end;gap:6px;margin-top:4px;opacity:0;transition:opacity .15s}.message:hover>.message-tools,.message:focus-within>.message-tools{opacity:1}@media (hover:none){.message-tools{opacity:1}}.message-tools .control{min-height:0;padding:2px 8px;font-size:12px}
    \(RemoteControlServer.webAppReplyStyles)
    \(RemoteControlServer.webAppActivityStyles)
    \(RemoteControlServer.webAppCheckpointStyles)
    .error-actions{display:flex;flex-wrap:wrap;gap:8px;margin-top:6px}.message.error .muted{margin:6px 0 0;color:var(--secondary)}
    .handoffs{display:grid;gap:6px;margin:8px 0}
    .muse-card{display:grid;gap:6px;padding:10px 12px;border:1px solid var(--line);border-left:3px solid var(--accent);border-radius:10px;background:var(--surface);font-size:13px}.muse-card.held{border-left-color:var(--orange)}.muse-card:not(.waiting):not(.held){border-left-color:var(--line)}
    .muse-label{font-size:12px;font-weight:600;color:var(--secondary)}.muse-text{margin:0;padding:8px;border-radius:8px;background:var(--surface-2);white-space:pre-wrap;overflow-wrap:anywhere}.muse-status{margin:0;color:var(--secondary);font-size:12px}.muse-card.held .muse-status{color:var(--orange)}
    .muse-actions{display:flex;flex-wrap:wrap;gap:6px}.muse-editor textarea{width:min(560px,80vw);font:inherit}.muse-editor h2{font-size:15px;margin:0 0 8px}
    .handoff-card{padding:9px 11px 4px;border:1px solid var(--line);border-radius:10px;background:var(--surface);font-size:13px}
    .handoff-card.result{border-left:3px solid var(--tertiary)}.handoff-card.result.completed{border-left-color:var(--green)}.handoff-card.result.needsInput{border-left-color:var(--orange)}.handoff-card.result.failed{border-left-color:var(--red)}
    .handoff-head{display:flex;align-items:flex-start;gap:7px}
    .handoff-icon{flex:none;width:16px;text-align:center;font-weight:800;color:var(--secondary)}
    .handoff-icon.completed{color:var(--green)}.handoff-icon.needsInput{color:var(--orange)}.handoff-icon.failed{color:var(--red)}.handoff-icon.running{color:var(--accent);animation:pulse 1.1s ease-in-out infinite}
    .handoff-title{display:flex;flex:1;flex-wrap:wrap;align-items:center;gap:3px 6px;min-width:0}
    .handoff-title strong{color:var(--secondary);font-size:12px}.handoff-card.needsInput .handoff-title strong{color:var(--text)}
    .handoff-tab{padding:0 6px;border-radius:999px;background:var(--surface-2);color:var(--secondary);font-size:11px;font-weight:600;overflow-wrap:anywhere}
    .handoff-summary{margin:3px 0 0 23px;font-weight:600;overflow-wrap:anywhere}
    .handoff-detail{margin:4px 0 0 23px;white-space:pre-wrap;overflow-wrap:anywhere}.handoff-history{margin:4px 0 0 23px;color:var(--secondary);font-size:12px}
    .handoff-foot{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:0 8px;margin:2px 0 0 23px;color:var(--secondary);font-size:12px;font-variant-numeric:tabular-nums}
    .handoff-open{min-height:36px;color:var(--accent);font-weight:600}
    :root{--child-ok:#1d7a33;--child-work:#9e5700;--child-bad:#c42b39;--child-lane:#06708f}@media(prefers-color-scheme:dark){:root{--child-ok:#35c759;--child-work:#ff9f0a;--child-bad:#ff6961;--child-lane:#64d2ff}}
    .remote-sidebar .session-tab.child-tab{position:relative;width:calc(100% - 14px);min-height:34px;margin-left:14px}.remote-sidebar .session-tab.child-tab:before{content:"";position:absolute;left:-8px;top:-3px;bottom:-3px;width:2px;border-radius:1px;background:var(--line)}.remote-sidebar .session-tab.child-tab .session-name{font-size:12.5px}
    html:not(.remote-sidebar) .session-tab.child-tab .session-select:before{content:"↳ ";content:"↳ "/"";color:var(--secondary)}
    .branch-glyph{flex:none;width:13px;height:13px;fill:none;stroke:currentColor;stroke-width:1.5;stroke-linecap:round}
    .child-card{display:grid;gap:7px;justify-items:start}.child-card>*{max-width:100%}
    .child-thread>summary{display:flex;flex-wrap:wrap;align-items:center;gap:6px;border-radius:999px}.child-thread>summary:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
    .child-lane,.child-tag{display:inline-flex;align-items:center;gap:5px;min-width:0;max-width:100%;padding:3px 9px;border-radius:999px;font-size:12px;font-weight:600}
    .child-lane{color:var(--child-lane);background:color-mix(in srgb,var(--child-lane) 13%,transparent)}.child-stacked{display:inline-flex;align-items:center;padding:2px 8px;border-radius:999px;font-size:11px;font-weight:600;color:var(--child-lane);background:color-mix(in srgb,var(--child-lane) 9%,transparent)}.session-tab .child-stacked{margin-left:4px;max-width:16ch;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}.child-tag{color:var(--secondary);background:var(--surface-2)}.child-tag>span{min-width:0;max-width:52ch;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
    .child-tag:before{content:"↩";content:"↩"/""}.child-tag:after{content:"⌄";content:"⌄"/"";transition:transform .12s}.child-thread[open] .child-tag:after{transform:rotate(180deg)}
    .child-thread-body{display:grid;gap:8px;margin:8px 0 2px 4px;padding-left:12px;border-left:2px solid var(--line)}
    .thread-link{position:relative;width:fit-content;max-width:min(78%,440px);padding-bottom:6px}.thread-bracket{position:absolute;left:-12px;top:calc(50% - 3px);width:9px;height:calc(50% + 15px);border:2px solid var(--thread-line);border-right:0;border-radius:9px 0 0 9px;pointer-events:none}
    .thread-start .thread-bracket{height:calc(50% + 3px);border-bottom:0;border-radius:9px 0 0 0}.thread-rest{position:relative;display:flow-root}.thread-rest:before{content:"";position:absolute;left:-12px;top:0;bottom:0;border-left:2px solid var(--thread-line);pointer-events:none}
    .message.thread-through,.message.thread-end{position:relative}.message.thread-through:after,.message.thread-end:after{content:"";position:absolute;left:-12px;top:-12px;pointer-events:none}.message.thread-through:after{bottom:0;border-left:2px solid var(--thread-line)}.message.thread-end:after{width:9px;height:24px;border:solid var(--thread-line);border-width:0 0 2px 2px;border-radius:0 0 0 9px}
    .thread-quote{display:block;max-width:100%;margin:0;padding:4px 10px;border:0;border-radius:13px;background:#3a5fcd;color:#fff;font:inherit;font-size:12px;font-weight:500;line-height:1.4;text-align:left;cursor:pointer}.thread-quote>span{display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;overflow-wrap:anywhere}.thread-quote:hover{background:#3358c4}
    .thread-replies{display:inline-flex;align-items:center;min-height:24px;margin-top:3px;padding:0;border:0;background:none;color:var(--secondary);font:inherit;font-size:12px;font-weight:600;cursor:pointer}.thread-replies:hover{color:var(--text)}
    #threadView{width:min(calc(100% - 24px),720px);max-width:none;height:min(calc(100% - 32px),920px);max-height:none;padding:0;border:0;background:transparent;color:var(--text);overflow:hidden}#threadView[open]{display:flex;flex-direction:column}#threadView::backdrop{background:var(--thread-scrim);-webkit-backdrop-filter:blur(22px) saturate(1.4);backdrop-filter:blur(22px) saturate(1.4)}
    .thread-bar{display:grid;grid-template-columns:44px 1fr 44px;align-items:center;padding:6px 4px}.thread-heading{grid-column:2;display:grid;justify-items:center;gap:1px}#threadTitle{font-size:15px}#threadCount{color:var(--secondary);font-size:12px}
    #threadClose{grid-column:3;width:40px;height:40px;padding:0;border:0;border-radius:50%;background:var(--chrome);color:var(--text);font-size:15px;font-weight:700;cursor:pointer;-webkit-backdrop-filter:blur(12px);backdrop-filter:blur(12px)}
    #threadBody{flex:1;overflow:auto;display:flex;flex-direction:column;gap:8px;padding:6px 14px 28px}.thread-bubble{max-width:82%;margin:0;padding:8px 13px;border-radius:18px;line-height:1.45;overflow-wrap:anywhere}.thread-bubble.mine{align-self:flex-end;background:#3a5fcd;color:#fff;white-space:pre-wrap}
    .thread-bubble.pip{align-self:flex-start;background:var(--thread-gray)}.thread-bubble.pip>:first-child{margin-top:0}.thread-bubble.pip>:last-child{margin-bottom:0}.thread-who{align-self:flex-start;margin:6px 0 -4px 13px;color:var(--secondary);font-size:11px;font-weight:600}.thread-note{align-self:center;text-align:center}.thread-retry{align-self:center}
    .child-prompt{justify-self:end;max-width:86%;margin:0;padding:6px 11px;border-radius:14px;background:#3a5fcd;color:#fff;font-size:13px;line-height:1.4;white-space:pre-wrap;overflow-wrap:anywhere}
    .child-reply p{margin:0;line-height:1.45}.child-who{display:block;color:var(--secondary);font-size:11px;font-weight:600}
    .child-files{margin:0;color:var(--secondary);font-size:12px;line-height:1.7;font-variant-numeric:tabular-nums}.child-files code{padding:0 4px;border-radius:4px;background:var(--surface-2);font-size:11.5px}
    .child-summary{margin:0;line-height:1.5}.child-note{margin:0;color:var(--secondary);font-size:12.5px}
    .child-meta{display:flex;flex-wrap:wrap;align-items:center;gap:6px}
    .child-chip.approval{min-height:32px;border:0;cursor:pointer}.child-chip{display:inline-flex;align-items:center;gap:5px;padding:3px 9px;border-radius:999px;background:var(--surface-2);color:var(--secondary);font-size:12px;font-weight:600;font-variant-numeric:tabular-nums}
    .child-chip.ok{color:var(--child-ok);background:color-mix(in srgb,var(--child-ok) 13%,transparent)}.child-chip.work{color:var(--child-work);background:color-mix(in srgb,var(--child-work) 13%,transparent)}.child-chip.bad{color:var(--child-bad);background:color-mix(in srgb,var(--child-bad) 12%,transparent)}
    .child-pulse{animation:pulse 1.1s ease-in-out infinite}@media(prefers-reduced-motion:reduce){.child-pulse{animation:none}}
    .child-link{min-height:32px;color:var(--accent);font-weight:600}.child-action{min-height:32px}
    .child-question{display:grid;gap:8px;width:min(100%,640px);padding:12px 13px;border:1px solid var(--line);border-radius:12px;background:var(--surface)}.child-question h4{margin:0;font-size:14px}.child-question>p{margin:0;line-height:1.45}
    .child-excerpt{margin:0;padding:8px 10px;border-radius:8px;background:var(--surface-2);font:11.5px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace;white-space:pre;overflow-x:auto}.child-excerpt:focus-visible{outline:2px solid var(--accent)}.child-excerpt .ours{color:var(--child-ok)}.child-excerpt .theirs{color:var(--child-lane)}.child-excerpt .ctx{color:var(--secondary)}
    .child-options{display:grid;gap:6px}.child-options .control{min-height:36px}
    .child-banner{display:flex;flex-wrap:wrap;align-items:center;gap:6px 9px;padding:7px 11px;border:1px solid var(--line);border-radius:10px;background:var(--surface);color:var(--secondary);font-size:12.5px}.child-banner .branch-glyph{color:var(--child-lane)}
    \(RemoteControlServer.webAppQueueStyles)
    .session-tab.home-tab .session-select{font-weight:650}
    .session-close[hidden]{display:none}.live-subagents{position:sticky;bottom:0;z-index:3;display:grid;gap:6px;max-height:45vh;overflow-y:auto;padding:8px 16px;background:var(--chrome);border-top:1px solid var(--line);backdrop-filter:blur(18px);-webkit-backdrop-filter:blur(18px)}.subagent{padding:8px 10px;border:1px solid var(--line);border-radius:8px;background:var(--surface);font-size:12px}.subagent.active{border-left:3px solid var(--accent)}.subagent-head{display:flex;align-items:flex-start;gap:7px}.subagent-head>.status-icon{flex:none;margin-top:2px}.subagent-title{display:flex;flex:1;flex-wrap:wrap;align-items:center;gap:3px 6px;min-width:0}.subagent-title strong{font-size:13px;overflow-wrap:anywhere}.subagent-badge{padding:0 5px;border-radius:4px;background:var(--surface-2);color:var(--secondary);font-size:10px}.subagent-stop{flex:none;min-height:32px;min-width:52px}.subagent-body{display:grid;gap:3px;margin:4px 0 0 21px;color:var(--secondary)}.subagent-now{color:var(--text);overflow-wrap:anywhere}.subagent-meta{font-variant-numeric:tabular-nums}.subagent-error{color:var(--red);font-weight:600;overflow-wrap:anywhere}.subagent-latest{margin:0 0 6px;color:var(--secondary);white-space:pre-wrap;overflow-wrap:anywhere}.subagent-step{display:flex;align-items:center;gap:7px;padding:2px 0;min-width:0}.subagent .disclosure{margin-top:3px}.status-icon.idle{color:var(--secondary)}
    .steps{margin-top:8px}.status-icon{display:inline-grid;place-items:center;width:14px;height:14px;border-radius:50%;font-size:10px;font-weight:800;color:var(--tertiary)}.status-icon.succeeded{color:var(--green)}.status-icon.failed{color:var(--red)}.status-icon.cancelled{color:var(--secondary)}.status-icon.running{color:var(--accent);animation:pulse 1.1s ease-in-out infinite}@keyframes pulse{50%{opacity:.35}}
    .step{margin:5px 0;border:1px solid var(--line);border-radius:7px;background:var(--surface)}.step>summary,.step-static{display:flex;align-items:center;gap:7px;padding:7px 9px;font-size:12px}.step>summary:after{content:"›";margin-left:auto;color:var(--tertiary);font-size:16px;transition:transform .12s}.step[open]>summary:after{transform:rotate(90deg)}.step-title{min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.tool-name{margin-left:auto;color:var(--tertiary);font:10px ui-monospace,SFMono-Regular,Menlo,monospace}.step>summary .tool-name{margin-left:8px}.step-details{display:grid;gap:8px;padding:0 9px 9px 30px}.detail-label{margin-bottom:4px;color:var(--secondary);font-size:10px;font-weight:600;text-transform:uppercase;letter-spacing:.04em}.step-details pre{max-height:180px;margin:0;padding:8px;border-radius:5px;background:var(--surface);overflow:auto;white-space:pre-wrap;word-break:break-word;color:var(--secondary);font:11px ui-monospace,SFMono-Regular,Menlo,monospace}
    .run-status{display:flex;align-items:center;gap:7px;color:var(--secondary);font-size:13px}.environment-line{font-size:12px;padding:0 2px}.environment-line.warn{color:#f5b841}.home-inputs{margin:8px 12px;padding:10px 12px;border:1px solid var(--accent);border-radius:10px;background:var(--surface);max-height:45vh;overflow:auto}.home-inputs h2{margin:0;font-size:14px}.home-inputs .input-card{margin:8px 0;gap:8px}.home-inputs pre{max-height:9em;overflow:auto;white-space:pre-wrap;margin:0}.home-inputs input{min-height:36px}.home-inputs .control{min-height:36px;padding:4px 14px}.home-input-status:empty{display:none}
    .older-history{display:flex;align-items:center;justify-content:center;gap:8px;min-height:28px;margin:0 0 8px;color:var(--secondary);font-size:13px}.older-history .spinner{visibility:hidden}.older-history[data-state=loading] .spinner{visibility:visible}.older-history.has-retry{justify-content:space-between}.older-history.has-retry .control{min-height:36px;padding:4px 14px}.sr-only{position:absolute;width:1px;height:1px;margin:-1px;padding:0;overflow:hidden;clip:rect(0 0 0 0);white-space:nowrap;border:0}
    .spinner{width:12px;height:12px;border:1.5px solid rgba(255,255,255,.2);border-top-color:var(--secondary);border-radius:50%;animation:spin .8s linear infinite}@keyframes spin{to{transform:rotate(360deg)}}.empty{margin:auto;color:var(--tertiary)}
    #pair{width:min(calc(100% - 32px),430px);margin:18vh auto 0;padding:22px;border:1px solid var(--line);border-radius:14px;background:var(--surface);box-shadow:0 18px 50px rgba(0,0,0,.2)}#pair h2{margin:0 0 7px;font-size:18px}#pair p{line-height:1.45}#pairControls{display:flex;gap:7px;margin-top:15px}#pair input{min-width:0;padding:9px 10px;border:1px solid var(--line);border-radius:8px;outline:0;background:var(--surface)}#pair input:focus{border-color:var(--accent)}
    #tabEditor{width:min(calc(100% - 32px),380px);padding:20px;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}#tabEditor::backdrop{background:rgba(0,0,0,.35)}#tabEditor form{display:grid;gap:12px}#tabName{width:100%;padding:8px;background:var(--surface);border:1px solid var(--line);border-radius:7px}.tab-actions{display:flex;justify-content:flex-end;gap:8px}#tabError,#actionError{color:var(--orange);font-size:12px}#actionError:not(:empty){padding:8px 14px}.session-close:disabled{opacity:.65;cursor:default}.session-menu{border:0;background:transparent;color:var(--secondary);padding:2px 5px}
    .section-header{display:flex;align-items:center;flex:none;border-radius:999px;color:var(--secondary)}.section-header.drop-target{outline:2px solid var(--accent)}.section-header[draggable=true]{cursor:grab}.section-header.dragging{opacity:.5}.section-toggle{display:flex;align-items:center;gap:5px;min-width:0;max-width:170px;padding:4px 4px 4px 9px;border:0;background:transparent;color:inherit;font-size:12px;font-weight:600;white-space:nowrap}.section-toggle .section-name{overflow:hidden;text-overflow:ellipsis}.section-toggle .section-count{color:var(--tertiary);font-weight:400}.section-header:hover{background:var(--surface);color:var(--text)}.section-menu{border:0;background:transparent;color:var(--tertiary);padding:2px 7px 2px 3px;opacity:.6}.section-header:hover .section-menu,.section-menu:focus-visible{opacity:1}
    .remote-sidebar .section-header{width:100%;min-height:30px;margin-top:6px;border-radius:7px}.remote-sidebar .section-toggle{flex:1;max-width:none;text-transform:uppercase;letter-spacing:.04em;font-size:11px}
    #sectionEditor{width:min(calc(100% - 32px),380px);padding:20px;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}#sectionEditor::backdrop{background:rgba(0,0,0,.35)}
    #locationEditor{width:min(calc(100% - 32px),420px);padding:20px;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}#locationEditor::backdrop{background:rgba(0,0,0,.35)}#locationEditor form{display:grid;gap:12px}#locationEditor p{margin:0;line-height:1.45}.location-row{display:flex;align-items:center;gap:10px;min-height:44px}.location-row input{width:20px;height:20px;flex:none;margin:0}.location-row input:disabled+span{opacity:.5}#locationButton{display:inline-flex;align-items:center;justify-content:center}.location-icon{flex:none}#locationButton.location-on{color:var(--accent,currentColor)}#locationButton.location-on .location-icon{fill:currentColor}#sectionEditor form{display:grid;gap:12px}#sectionName,#tabNewSection{width:100%;padding:8px;background:var(--surface);border:1px solid var(--line);border-radius:7px}#sectionActions{flex-wrap:wrap;justify-content:flex-start}#sectionError{color:var(--orange);font-size:12px}#tabSection{max-width:none;width:100%;height:32px;border:1px solid var(--line);background:var(--surface);color:var(--text)}
    .prompt-usage{margin-top:4px}.prompt-usage>summary{font-size:11px}.usage-table{margin:6px 0 2px 19px;max-width:340px;color:var(--text)}.usage-title{margin-top:6px;color:var(--secondary);font-size:11px;font-weight:600}.usage-table dl{display:grid;grid-template-columns:1fr auto;gap:2px 12px;margin:3px 0;font-size:12px}.usage-table dd{margin:0;text-align:right;font-variant-numeric:tabular-nums}.prompt-preview{white-space:pre-wrap}.prompt-preview.clipped{max-height:11.2em;overflow:hidden}#promptReader{width:min(calc(100% - 24px),680px);border:1px solid var(--line);border-radius:12px;background:Canvas;color:var(--text)}#promptReader::backdrop{background:rgba(0,0,0,.35)}#promptPage{height:55vh;overflow:auto;white-space:pre-wrap;overflow-wrap:anywhere;font:inherit}
    @media(max-width:620px){.prompt-row{padding-inline:12px}.tools{padding-inline:10px;flex-wrap:wrap;row-gap:6px}.connection-label{display:none}.session-tab{max-width:145px}.session-select{max-width:115px}#messages{padding:14px 12px 22px}.live-subagents{padding:8px 12px}}
    .remote-sidebar{--sidebar-width:clamp(136px,30vw,240px)}.remote-sidebar #app{padding-left:var(--sidebar-width)}
    #sessionSidebar{position:fixed;inset:0 auto 0 0;z-index:5;display:flex;flex-direction:column;width:var(--sidebar-width);background:var(--chrome);border-right:1px solid var(--line)}
    #sessionSidebarHeader{display:flex;align-items:center;justify-content:space-between;gap:8px;flex:none;padding:12px;font-size:13px}#sessionSidebarHeader #newSection{margin-left:auto}#newSection svg{display:block}
    .remote-sidebar #sessions{flex:1;min-height:0;flex-direction:column;gap:4px;padding:0 8px 8px;overflow-x:hidden;overflow-y:auto;overscroll-behavior-y:contain;scrollbar-width:thin}
    .remote-sidebar #sessions::-webkit-scrollbar{display:initial;width:6px}.remote-sidebar #sessions::-webkit-scrollbar-thumb{background:var(--line);border-radius:3px}
    .remote-sidebar .session-tab{width:100%;max-width:none;min-height:40px;border-radius:8px}.remote-sidebar .session-tab.active{background:var(--surface-2);box-shadow:inset 3px 0 var(--accent)}
    .remote-sidebar .session-select{flex:1;max-width:none;padding:9px 6px 9px 9px;text-align:left;white-space:normal;overflow-wrap:anywhere;line-height:1.35}
    .remote-sidebar .session-close{opacity:1}.remote-sidebar .session-menu{flex:none}.remote-sidebar .tools,.remote-sidebar .prompt-row{flex-wrap:wrap}.remote-sidebar .prompt-row input{flex:1 1 80px}
    .session-name{font-weight:600}.session-status{display:block;margin-top:4px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:var(--secondary);font-size:11px;font-weight:400}
    .mascot-thinking-indicator{display:inline-block;flex:none;width:18px;height:18px;margin-right:4px;vertical-align:-4px;background:transparent;border:0;border-radius:0;box-shadow:none;visibility:hidden}
    [data-streaming=true] .mascot-thinking-indicator,.run-status .mascot-thinking-indicator{visibility:visible;animation:cantrip-think-bob 2.2s ease-in-out infinite}
    @keyframes cantrip-think-bob{0%,100%{transform:rotate(-3deg)}50%{transform:rotate(3deg)}}
    #sessionProgress{min-width:0;padding:0 14px 9px;font-size:12px}#sessionProgress .mascot-thinking-indicator,#sessionProgress .waiting-indicator{margin:0}#sessionProgressText{display:-webkit-box;min-width:0;overflow:hidden;overflow-wrap:anywhere;-webkit-line-clamp:2;-webkit-box-orient:vertical;line-height:1.35}
    [data-cantrip-connected=false] .mascot-thinking-indicator,[data-cantrip-connected=false].remote-sidebar .status-icon.running,[data-cantrip-connected=false].remote-sidebar .activity-strip-glyph .spinner{animation:none;opacity:.55}
    @media(prefers-reduced-motion:reduce){.mascot-thinking-indicator,.spinner,.status-icon.running{animation:none}}
    .session-tab[draggable=true]{cursor:grab}.session-tab.drop-target{outline:2px solid var(--accent);outline-offset:-2px}
    #modelEditor{width:min(calc(100% - 24px),480px);max-height:90vh;overflow:auto;padding:20px;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}
    #modelEditor::backdrop{background:rgba(0,0,0,.35)}#modelForm{display:grid;gap:14px}#modelForm label{display:grid;gap:6px}
    #modelForm select{width:100%;max-width:none;min-height:44px;border:1px solid var(--line);font-size:14px;color:var(--text)}
    #modelEditor button{min-height:44px}#modelForm select:focus-visible,#modelEditor button:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
    #modelError{color:var(--text);font-size:13px}#modelForm .tab-actions{flex-wrap:wrap}#modelForm input{width:24px;height:24px}
    #privateEditor{width:min(calc(100% - 24px),480px);max-height:90vh;overflow:auto;padding:20px;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}
    #privateEditor::backdrop{background:rgba(0,0,0,.35)}#privateForm{display:grid;gap:14px}#privateForm label{display:grid;gap:6px}#privateForm label.private-check{display:flex;gap:8px;align-items:center}#privateTools{display:grid;gap:8px;border:1px solid var(--line);border-radius:10px;padding:10px}#privateToolServers{display:grid;gap:8px;max-height:260px;overflow:auto}#privateToolServers code{font-size:12px;white-space:normal;word-break:break-word}
    #privateForm input,#privateForm select,#privateForm textarea{box-sizing:border-box;width:100%;max-width:none;min-height:44px;background:Canvas;color:var(--text);border:1px solid var(--line);padding:8px;font:inherit}
    #privateForm .tab-actions{flex-wrap:wrap}#privateForm button{min-height:44px}#privateForm :focus-visible{outline:2px solid var(--accent);outline-offset:2px}
    #inputEditor{width:min(calc(100% - 24px),580px);max-height:90vh;overflow:auto;padding:20px;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}
    #inputEditor::backdrop{background:rgba(0,0,0,.35)}.input-card{display:grid;gap:12px;margin:16px 0;padding:12px;border:1px solid var(--line);border-radius:10px}
    #desktopEditor{width:min(calc(100% - 24px),1000px);max-height:92vh;overflow:auto;padding:18px;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}
    #policyEditor{width:min(calc(100% - 24px),820px);max-height:92vh;overflow:auto;padding:18px;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}#policyEditor::backdrop{background:rgba(0,0,0,.35)}
    .policy-rule{display:grid;gap:4px;padding:10px 0;border-top:1px solid var(--line)}.policy-head{display:flex;flex-wrap:wrap;align-items:center;gap:8px}.policy-head strong{flex:1;min-width:140px;overflow-wrap:anywhere}.policy-rule .muted{overflow-wrap:anywhere}.policy-rule.off{opacity:.55}
    .policy-effect{font-size:12px;font-weight:600;padding:2px 8px;border-radius:999px;border:1px solid var(--line)}.policy-effect.deny{color:#b42318}.policy-effect.ask{color:#b54708}.policy-effect.allow{color:#067647}
    #policyEditor textarea{width:100%;min-height:90px;font:12px ui-monospace,monospace}#policyJSON{min-height:260px}#policyEditor button,#policyEditor select{min-height:44px}#policyEditor details{margin-top:12px}#policyEditor form{display:grid;gap:8px}
    .privacy-badge{display:flex;align-items:flex-start;gap:5px;width:fit-content;max-width:100%;min-height:22px;margin-top:5px;padding:2px 8px;border:1px solid var(--line);border-radius:11px;color:var(--secondary);font-size:11px;font-weight:600;line-height:16px;cursor:default}.privacy-badge .privacy-label{min-width:0;overflow-wrap:anywhere}.privacy-badge.enforce{color:var(--text)}.privacy-badge.enforce.route-local{border-color:var(--accent);color:color-mix(in srgb,var(--accent) 80%,var(--text))}.privacy-slot{visibility:hidden}
    .privacy-glyph{flex:none;width:12px;height:16px;fill:none;stroke:currentColor;stroke-width:1.4;stroke-linecap:round;stroke-linejoin:round}.policy-effect.privacy-route{display:inline-flex;align-items:center;gap:4px;color:var(--text)}.policy-effect.privacy-route .privacy-glyph{height:14px}
    .privacy-gate{margin-top:16px;border-top:1px solid var(--line)}.privacy-gate h4{margin:16px 0 4px;font-size:13px}.privacy-controls,.privacy-classifier,.privacy-route{display:flex;flex-wrap:wrap;align-items:center;gap:6px 12px}.privacy-route{padding:6px 0;border-top:1px solid var(--line)}.privacy-route>label{flex:1 1 180px;min-width:0;overflow-wrap:anywhere}.privacy-classifier>span{flex:1 1 220px;min-width:0;overflow-wrap:anywhere}
    .privacy-gate select{flex:0 1 auto;width:auto;max-width:100%;height:auto;min-width:0;padding:6px 8px;border:1px solid var(--line);border-radius:7px;background:Canvas;color:var(--text);font-size:14px}.privacy-route select{flex:1 1 240px}#privacyTestResult:not(:empty),#privacyGateError:not(:empty){margin-top:6px;overflow-wrap:anywhere}#privacyTestResult.failed{color:var(--text)}
    #mcpEditor,#backendsEditor{width:min(calc(100% - 24px),760px);max-height:92vh;overflow:auto;padding:18px;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}#mcpEditor::backdrop,#backendsEditor::backdrop{background:rgba(0,0,0,.35)}#secretsEditor{width:min(calc(100% - 24px),640px);max-height:92vh;overflow:auto;padding:18px;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}#secretsEditor::backdrop{background:rgba(0,0,0,.35)}#secretsEditor button{min-height:44px}.secret-row{display:flex;gap:10px;align-items:baseline;padding:6px 0;border-top:1px solid var(--line)}.secret-row code{font-weight:600}
    __SETTINGS_WEB_STYLES__
    .mcp-row{border-top:1px solid var(--line);padding:10px 0;display:flex;flex-direction:column;gap:6px}.mcp-head{display:flex;gap:8px;align-items:center;flex-wrap:wrap}.mcp-head strong{flex:1}.mcp-status{font-size:13px}.mcp-status.attn{color:var(--accent,#0a84ff)}.mcp-status.warn{color:#c76a00}
    .mcp-switches{display:flex;gap:12px;flex-wrap:wrap;align-items:center;font-size:13px}.mcp-switches label{display:inline-flex;align-items:center;gap:4px}@media(pointer:coarse){.mcp-switches label{min-height:44px;padding:0 4px}}.mcp-scope{border:0;margin:0;padding:0;display:flex;gap:12px;flex-wrap:wrap;align-items:center;font-size:13px}.mcp-scope legend{float:left;margin-right:4px;padding:0;color:var(--secondary)}.mcp-page img{max-width:100%;max-height:340px;border:1px solid var(--line);border-radius:8px}#mcpEditor button,#skillsEditor button,#backendsEditor button,#backendsEditor .backend-link{min-height:44px}.backend-lines{font-size:13px;display:flex;flex-direction:column;gap:2px}.backend-code{font:600 22px ui-monospace,Menlo,monospace;letter-spacing:.08em;user-select:all}.backend-link{display:inline-flex;align-items:center}.backend-paste{display:flex;gap:8px;flex-wrap:wrap;margin-top:8px}.backend-paste input{flex:1;min-width:180px;min-height:44px;padding:8px;font:16px ui-monospace,Menlo,monospace;background:var(--surface);color:var(--text);border:1px solid var(--line);border-radius:7px}.mcp-warn{color:#c76a00;font-size:13px;margin:0}
    #desktopEditor::backdrop{background:rgba(0,0,0,.35)}#desktopEditor .tab-actions{flex-wrap:wrap}#desktopEditor button,#desktopEditor select{min-height:44px}
    #desktopViewport{height:380px;overflow:auto;border:1px solid var(--line)}#desktopImage{display:block;max-width:none;height:auto;width:100%}
    #desktopText{width:100%;box-sizing:border-box;min-height:44px}#desktopPermissions>div{margin:12px 0}
    .input-card input,.input-card textarea,.input-card select{box-sizing:border-box;width:100%;max-width:none;min-height:44px;background:Canvas;color:var(--text);border:1px solid var(--line);padding:8px;font:inherit}
    .input-card .tab-actions{flex-wrap:wrap}.input-card pre{max-height:240px;overflow:auto;white-space:pre-wrap}
    .input-detail{max-height:240px;overflow:auto;min-width:0}.input-detail .prose>:first-child{margin-top:0}.input-detail .prose>:last-child{margin-bottom:0}
    .input-images{display:flex;gap:8px;overflow-x:auto;padding-bottom:2px}.input-image{display:flex;flex:none;flex-direction:column;align-items:flex-start;gap:4px;width:min-content;min-width:96px;margin:0}
    .input-image figcaption{font-size:12px;line-height:1.3;color:var(--secondary);overflow-wrap:anywhere}.input-images .mac-image{flex:none;margin:0;max-width:none}
    .input-images .mac-image img{height:120px;width:auto;max-width:200px;max-height:none}.input-images .mac-image-status{width:96px;min-height:120px;padding:6px;text-align:center}
    #tasksPanel{width:min(calc(100% - 24px),720px);max-height:90vh;overflow:auto;padding:0;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}
    #tasksPanel::backdrop,#backgroundPanel::backdrop{background:rgba(0,0,0,.35)}
    #backgroundPanel{width:min(calc(100% - 24px),760px);max-height:90vh;overflow:auto;padding:0;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}
    #backgroundPanel .control{min-height:44px;padding:4px 14px}#backgroundTitle{font-size:16px}#backgroundTitle:focus{outline:0}#backgroundPanel button:focus-visible{outline:2px solid var(--accent);outline-offset:2px}#backgroundBody{padding:12px 14px 16px}#backgroundError:not(:empty){padding:8px 14px;color:#f87171}
    .bg-list{display:grid;gap:10px;margin:0;padding:0;list-style:none}.bg-run{display:grid;gap:4px;padding:11px 12px;border:1px solid var(--line);border-radius:11px;background:var(--surface)}
    .bg-run .run-summary{white-space:pre-wrap}.bg-pipe{display:grid;gap:5px;margin:3px 0 1px}.bg-pipe-bar{display:flex;gap:3px;height:5px}.bg-pipe-bar>span{flex:1;position:relative;overflow:hidden;border-radius:999px;background:var(--surface-2)}.bg-pipe-bar>.done{background:var(--green)}.bg-pipe-bar .fill{position:absolute;top:0;bottom:0;left:0;min-width:4px;border-radius:999px;background:var(--accent)}.bg-pipe-bar .fill.sweep{width:35%;animation:cd-sweep 1.6s ease-in-out infinite}.bg-pipe.stalled .fill{opacity:.55}.bg-pipe-names{display:flex;flex-wrap:wrap;gap:2px 12px;font-size:11px;color:var(--tertiary)}.bg-pipe-names span{white-space:nowrap}.bg-pipe-names .done{color:var(--secondary)}.bg-pipe-names .now{color:var(--accent);font-weight:650}.bg-pipe-names span::before{display:inline-block;margin-right:4px;vertical-align:1px}.bg-pipe-names .done::before{content:"✓";vertical-align:0}.bg-pipe-names .now::before{content:"";width:7px;height:7px;border-radius:50%;background:currentColor}.bg-pipe-names .todo::before{content:"";width:5px;height:5px;border-radius:50%;border:1px solid currentColor}@media(prefers-reduced-motion:reduce){.bg-pipe-bar .fill.sweep{animation:none;width:100%;opacity:.35}}.bg-job-log{font:12px/1.4 ui-monospace,SFMono-Regular,Menlo,monospace;display:-webkit-box;-webkit-line-clamp:3;-webkit-box-orient:vertical;overflow:hidden}.bg-tab-tasks{display:grid;gap:6px;margin:0 0 10px}.bg-tab-head{display:flex;align-items:baseline;gap:4px;min-height:32px;padding:4px 6px;border:0;border-radius:8px;background:transparent;color:var(--text);font:inherit;text-align:left;cursor:pointer}.bg-tab-head:hover{background:var(--surface)}.bg-tab-head:focus-visible{outline:2px solid var(--accent);outline-offset:1px}.bg-tab-open{margin-left:auto;color:var(--accent);font-size:12px}.session-bg{display:inline-flex;align-items:center;margin-left:5px;color:var(--orange,#c2410c);font-size:11px;font-weight:650;font-variant-numeric:tabular-nums}.bg-head{font-size:11px;font-weight:700;letter-spacing:.04em;text-transform:uppercase;color:var(--secondary);margin:4px 0 8px}
    .bg-log{display:grid;gap:12px}.bg-log .message{margin:0}.tasks-bar{position:sticky;top:0;z-index:1;display:flex;align-items:center;gap:8px;padding:10px 14px;border-bottom:1px solid var(--line);background:Canvas}
    #tasksPanel .control{min-height:44px;padding:4px 14px}#tasksPanel button:focus-visible,#tasksPanel summary:focus-visible,#tasksSearch:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
    #artifactsPanel{width:min(calc(100% - 24px),860px);max-height:90vh;overflow:auto;padding:0;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}#artifactsPanel::backdrop{background:rgba(0,0,0,.35)}
    #artifactsPanel .control{min-height:44px;padding:4px 14px}#artifactsPanel button:focus-visible{outline:2px solid var(--accent);outline-offset:2px}#artifactsTitle{font-size:16px}#artifactsTitle:focus{outline:0}
    #artifactsError:not(:empty){margin:10px 14px 0;color:var(--red);font-size:13px}#artifactsBody{padding:10px 14px 16px}.artifact-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(170px,1fr));gap:12px;margin:0;padding:0;list-style:none}.artifact-grid li{position:relative}
    .artifact-card{display:grid;gap:6px;box-sizing:border-box;width:100%;height:100%;align-content:start;padding:8px;border:1px solid var(--line);border-radius:12px;background:var(--surface);color:inherit;font:inherit;text-align:left;cursor:pointer}.artifact-card:hover{background:var(--surface-2)}.artifact-card[aria-busy="true"]{opacity:.6}
    .artifact-thumb{display:grid;place-items:center;aspect-ratio:4/3;overflow:hidden;border-radius:8px;background:var(--surface-2);color:var(--secondary);font-size:13px;font-weight:650;letter-spacing:.04em}.artifact-thumb img{width:100%;height:100%;object-fit:cover}
    .artifact-title{display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;font-size:14px;font-weight:600;overflow-wrap:anywhere}.artifact-meta{display:flex;justify-content:space-between;gap:6px;color:var(--secondary);font-size:12px}
    .artifact-actions{position:absolute;top:14px;right:14px;display:flex;gap:6px}.artifact-action{display:grid;place-items:center;width:36px;height:36px;padding:0;border:0;border-radius:18px;background:rgba(0,0,0,.6);color:#fff;opacity:.85}.artifact-action:hover,.artifact-action:focus-visible{background:rgba(0,0,0,.82);opacity:1}.artifact-action[aria-busy="true"]{opacity:.5;cursor:progress}.artifact-action svg{width:18px;height:18px}
    #tasksTitle{min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-size:16px}#tasksTitle:focus{outline:0}
    #tasksError:not(:empty){margin:10px 14px 0;color:var(--red);font-size:13px}#tasksSearch{display:block;box-sizing:border-box;width:calc(100% - 28px);min-height:40px;margin:12px 14px 0;padding:6px 10px;border:1px solid var(--line);border-radius:9px;background:var(--surface);color:var(--text);font:inherit}
    #tasksBody{padding:10px 14px 16px}.tasks-empty{padding:18px 2px;font-size:14px}.task-list,.record-list,.run-list{display:grid;gap:8px;margin:0;padding:0;list-style:none}
    .task-card{display:grid;gap:4px;box-sizing:border-box;width:100%;min-height:44px;padding:11px 12px;border:1px solid var(--line);border-radius:11px;background:var(--surface);color:inherit;font:inherit;text-align:left}.task-card:hover{background:var(--surface-2)}
    .task-title{font-size:15px;overflow-wrap:anywhere}.task-meta{color:var(--secondary);font-size:12px}.task-run,.run-summary{color:var(--secondary);font-size:13px;line-height:1.4;white-space:pre-line;overflow-wrap:anywhere}
    .task-run{display:-webkit-box;-webkit-line-clamp:4;-webkit-box-orient:vertical;overflow:hidden}.run-list li{display:grid;gap:3px;padding:9px 0;border-top:1px solid var(--line)}
    .task-facts,.record-details dl{display:grid;grid-template-columns:minmax(100px,max-content) 1fr;gap:5px 14px;margin:0 0 12px;font-size:13px}.task-facts dt,.record-details dt{color:var(--secondary)}.task-facts dd,.record-details dd{margin:0;white-space:pre-wrap;overflow-wrap:anywhere}
    .task-detail h3,.record-details h3{margin:6px 0 2px;color:var(--tertiary);font-size:11px;font-weight:650;letter-spacing:.04em;text-transform:uppercase}
    .record-group{border-bottom:1px solid var(--line)}.record-group:last-child{border-bottom:0}.record-group>summary{display:flex;align-items:center;gap:8px;min-height:48px;padding:2px}
    .record-group>summary:after{content:"›";margin-left:auto;color:var(--tertiary);font-size:22px;line-height:1;transition:transform .12s}.record-group[open]>summary:after{transform:rotate(90deg)}
    .record-group.searching>summary{cursor:default}.record-group.searching>summary:after{content:none}.record-group>.record-list,.group-empty{margin:0 0 12px}
    .group-title{font-size:16px;font-weight:650}.group-count{min-width:22px;padding:1px 8px;border-radius:999px;background:var(--surface-2);color:var(--secondary);font-size:12px;font-weight:650;text-align:center;font-variant-numeric:tabular-nums}
    .record{border:1px solid var(--line);border-radius:11px;background:var(--surface)}.record>summary{display:grid;gap:3px;min-height:44px;padding:10px 12px}.record>summary:hover{background:var(--surface-2);border-radius:11px}
    .record-head{display:flex;align-items:baseline;gap:8px}.record-title{flex:1;min-width:0;font-weight:650;overflow-wrap:anywhere}
    .record-badge{flex:none;max-width:55%;padding:2px 8px;border-radius:999px;background:var(--surface-2);background:color-mix(in srgb,var(--tone,var(--accent)) 14%,transparent);color:var(--tone,var(--accent));font-size:11px;font-weight:650;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .record-badge.rejected{--tone:var(--red)}.record-badge.offer{--tone:var(--green)}.record-badge.applied{--tone:var(--orange)}
    .record-subtitle{display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;color:var(--secondary);font-size:13px;overflow-wrap:anywhere}.record-date{color:var(--secondary);font-size:12px}
    .record-details{padding:2px 12px 12px}.record-details a{color:var(--accent);overflow-wrap:anywhere}@media(max-width:480px){.task-facts,.record-details dl{grid-template-columns:1fr;gap:1px}.task-facts dd,.record-details dd{margin-bottom:7px}}
    #uiUpdateStatus:not(:empty){padding:8px 14px}
    .prompt-row{position:relative}.slash-popover{position:absolute;top:calc(100% + 2px);left:10px;right:10px;z-index:6;max-width:720px;max-height:320px;overflow-y:auto;overscroll-behavior:contain;padding:4px;border:1px solid var(--line);border-radius:10px;background:Canvas;color:var(--text);box-shadow:0 12px 32px rgba(0,0,0,.28)}.slash-popover.above{top:auto;bottom:calc(100% + 2px)}@media(prefers-color-scheme:dark){.slash-popover{background:#2a2b30}}
    .slash-row{display:grid;grid-template-columns:fit-content(45%) minmax(0,1fr) auto;grid-template-areas:"cmd desc source" "note note note";align-items:baseline;gap:1px 12px;padding:7px 10px;border-radius:7px;cursor:pointer}.slash-row:hover{background:var(--surface)}.slash-row[aria-selected=true]{background:var(--surface-2);box-shadow:inset 3px 0 var(--accent)}.slash-row[aria-disabled=true]{cursor:default}.slash-row[aria-disabled=true]:hover{background:transparent}.slash-row[aria-disabled=true] .slash-cmd,.slash-row[aria-disabled=true] .slash-desc,.slash-row[aria-disabled=true] .slash-source{opacity:.5}
    .slash-cmd{grid-area:cmd;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font:12.5px/1.4 ui-monospace,SFMono-Regular,Menlo,monospace}.slash-name{font-weight:650}.slash-hint{margin-left:6px;color:var(--secondary)}.slash-desc{grid-area:desc;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:var(--secondary);font-size:13px;line-height:1.4}.slash-source{grid-area:source;padding:0 6px;border-radius:4px;background:var(--surface-2);color:var(--secondary);font-size:10px;font-weight:600;line-height:1.6;white-space:nowrap}.slash-note{grid-area:note;color:var(--secondary);font-size:12px;line-height:1.35;overflow-wrap:anywhere}
    .slash-info{display:flex;align-items:center;gap:7px;padding:7px 10px;color:var(--secondary);font-size:12px;line-height:1.35;overflow-wrap:anywhere}#slashList:not(:empty)~.slash-info{border-top:1px solid var(--line)}.slash-info .spinner{flex:none}
    @media(max-width:620px){.slash-popover{left:8px;right:8px}.slash-row{grid-template-columns:minmax(0,1fr) auto;grid-template-areas:"cmd source" "desc desc" "note note";padding:8px 10px}.slash-desc{display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;white-space:normal;overflow-wrap:anywhere}}@media(pointer:coarse){.slash-row,.slash-info{min-height:44px}}
    .mention-row{grid-template-columns:minmax(0,1fr);grid-template-areas:"cmd" "desc"}.mention-row .slash-cmd{font:inherit;font-size:13.5px}.mention-row .slash-desc{white-space:normal;overflow-wrap:anywhere}
    .mention{color:var(--accent);font-weight:650}button.mention{display:inline;padding:0;border:0;background:none;font:inherit;font-weight:650;color:var(--accent);text-decoration:underline;text-decoration-thickness:1px;text-underline-offset:2px}button.mention:focus-visible{outline:2px solid var(--accent);outline-offset:2px;border-radius:3px}
    .mention-chips{display:flex;flex-wrap:wrap;gap:6px;padding:6px 10px 0}.mention-chips:empty{display:none}.mention-chip{display:inline-flex;align-items:center;gap:2px;max-width:100%;padding:1px 2px 1px 10px;border:1px solid var(--line);border-radius:999px;background:var(--surface-2);color:var(--accent);font-size:12.5px;font-weight:650}.mention-chip>span{min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.mention-chip>button{flex:none;width:24px;height:24px;border:0;border-radius:50%;background:transparent;color:var(--secondary);font-size:15px;line-height:1}.mention-chip>button:hover{background:var(--surface)}.mention-chip>button:focus-visible{outline:2px solid var(--accent)}@media(pointer:coarse){.mention-chip>button{width:36px;height:36px}}
    .link-card-stack{display:grid;gap:10px;margin-top:10px;max-width:420px}
    .link-card{display:flex;flex-direction:column;overflow:hidden;border:1px solid var(--line);border-radius:16px;background:var(--surface);color:var(--text);text-decoration:none;transition:transform .12s,background .12s}
    .link-card:hover{background:var(--surface-2)}.link-card:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
    .link-card-hero{display:grid;place-items:center;width:100%;height:190px;background:#fff;overflow:hidden}.link-card-hero img{width:100%;height:100%;object-fit:contain}
    .link-card-body{display:grid;gap:3px;padding:12px 14px}.link-card-title{font-size:15px;font-weight:700;line-height:1.3;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;overflow-wrap:anywhere}
    .link-card-domain{display:flex;align-items:center;gap:6px;min-width:0;color:var(--secondary);font-size:13px;line-height:1.3}.link-card-domain span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0}
    .link-card-favicon{display:block;width:16px;height:16px;margin:0;border-radius:4px;flex:none;object-fit:cover}.link-card-favicon[hidden]{display:none}
    .link-card.compact{flex-direction:row;align-items:center;gap:12px;padding:10px 14px}.link-card.compact .link-card-body{padding:0;min-width:0;flex:1}
    .link-card-icon{display:grid;place-items:center;width:36px;height:36px;border-radius:10px;background:var(--surface-2);color:var(--secondary);font-size:16px;flex:none}
    .link-card-icon svg{width:18px;height:18px}
    .workspace-cards,.workspace-run{margin-bottom:14px}.workspace-run{display:grid;gap:4px}.record-cards{padding:0 12px}.record-cards:empty{display:none}.run-list .cd-card,.run-list .place-card{max-width:100%}
    .cd-card{margin-top:10px;max-width:760px;border:1px solid var(--line);border-radius:16px;overflow:hidden;background:linear-gradient(180deg,#21304a 0%,#1c232d 60%);color:#f3f4f6}.cd-card.has-map{background:#1c232d}
    .cd-card>.cd-strip,.cd-card>.cd-chart,.cd-card>.cd-list,.cd-card>.cd-kv,.cd-card>.place-card,.cd-card>.cd-foot{border-top:1px solid rgba(255,255,255,.1)}.cd-card>:first-child{border-top:0}
    .cd-card .place-card{margin-top:0;max-width:none;border-left:0;border-right:0;border-bottom:0;border-radius:0}.place-card.no-legend{min-height:260px}
    .cd-icon{display:inline-flex;align-items:center;justify-content:center;width:20px;height:20px;flex:none}.cd-icon svg{width:100%;height:100%}.cd-icon.glyph{font-size:15px;line-height:1}
    .cd-icon.sun{color:#ffcc40}.cd-icon.moon{color:#e8e3c4}.cd-icon.wet{color:#8ccaff}.cd-icon.cloud{color:#d5dae2}.cd-icon.star{color:#f5b841}
    .cd-head{display:flex;align-items:flex-start;gap:12px;padding:14px 16px}.cd-info{flex:1;min-width:0}.cd-lead{width:22px;height:22px;margin-top:1px;color:#8ccaff}
    .cd-title{font-size:15px;font-weight:700;line-height:1.3;color:#fff;overflow-wrap:anywhere}.cd-sub{display:flex;align-items:center;gap:4px;margin-top:2px;font-size:11.5px;color:#c9d0da}.cd-sub-icon{width:10px;height:10px}
    .cd-line{margin-top:2px;font-size:12px;color:#c9d0da}.cd-line.first{margin-top:5px;font-size:13px;color:#e5e7eb}
    .cd-stat{display:flex;align-items:center;gap:6px;flex:none}.cd-stat-value{font-size:40px;font-weight:300;line-height:1;color:#fff;font-variant-numeric:tabular-nums}.cd-stat-icon{width:32px;height:32px}
    .cd-statblock{padding:2px 16px 12px}.cd-stat-label{font-size:11px;font-weight:700;letter-spacing:.04em;text-transform:uppercase;color:#9ca3af}.cd-stat-row{display:flex;align-items:center;gap:8px;margin-top:3px}.cd-statblock .cd-stat-value{font-size:30px;font-weight:400}.cd-statblock .cd-stat-icon{width:24px;height:24px;color:#8ccaff}
    .cd-kv{padding:4px 0}.cd-kv-row{display:flex;justify-content:space-between;gap:12px;padding:7px 16px;font-size:13px;border-bottom:1px solid rgba(255,255,255,.06)}.cd-kv-row:last-child{border-bottom:0}.cd-kv-key{color:#c9d0da}.cd-kv-value{color:#fff;font-weight:650;text-align:right;overflow-wrap:anywhere}
    .cd-strip{display:flex;gap:2px;overflow-x:auto;padding:10px;scrollbar-width:thin}
    .cd-strip-item{flex:none;display:grid;justify-items:center;gap:3px;width:54px;font-size:11.5px;color:#d1d5db}.cd-strip-value{font-size:13.5px;font-weight:650;color:#fff;font-variant-numeric:tabular-nums}.cd-strip-item .cd-note{min-height:13px}
    .cd-note{font-size:10.5px;font-weight:650;color:#9ca3af}.cd-note.accent{color:#8ccaff}.cd-note.positive{color:#34d399}.cd-note.negative{color:#f87171}.cd-note.warning{color:#f5b841}.cd-item .cd-note,.place-item .cd-note{font-size:11px;font-weight:500}
    .cd-chart{padding:4px 0}
    .cd-chart-row{display:grid;grid-template-columns:52px 26px 38px 36px minmax(40px,1fr) 36px;align-items:center;gap:8px;padding:6px 16px;font-size:13px;border-bottom:1px solid rgba(255,255,255,.06)}.cd-chart-row:last-child{border-bottom:0}
    .cd-chart-label{font-weight:600}.cd-chart-low{color:#c9d0da;text-align:right;font-variant-numeric:tabular-nums}.cd-chart-high{color:#fff;font-weight:650;text-align:right;font-variant-numeric:tabular-nums}
    .cd-bar{position:relative;height:5px;border-radius:999px;background:rgba(255,255,255,.14)}.cd-bar span{position:absolute;top:0;bottom:0;border-radius:999px;background:linear-gradient(90deg,#5ac8fa,#ffcc40)}
    .cd-list{padding:2px 0}.cd-list-toggle{display:flex;align-items:center;gap:7px;width:100%;min-height:34px;padding:8px 16px;border:0;background:transparent;color:#9ca3af;font:inherit;text-align:left;cursor:pointer}.cd-list-toggle:focus-visible{outline:2px solid #8ccaff;outline-offset:-2px}.cd-list-toggle .cd-chevron{display:inline-block;width:10px;font-size:17px;font-weight:600;line-height:1;text-align:center;transition:transform .15s}.cd-list-toggle[aria-expanded=true] .cd-chevron{transform:rotate(90deg)}.cd-list-head-text{flex:1;font-size:11px;font-weight:700;letter-spacing:.04em;text-transform:uppercase}.cd-list-sum{font-size:11.5px;font-weight:500;color:#d1d5db}.cd-list-sum.positive{color:#34d399}.cd-list-sum.negative{color:#f87171}.cd-list-sum.warning{color:#f5b841}.cd-list-sum.accent{color:#8ccaff}.cd-list-toggle[aria-expanded=true]{border-bottom:1px solid rgba(255,255,255,.08)}.cd-list-rows[hidden]{display:none}@media(prefers-reduced-motion:reduce){.cd-list-toggle .cd-chevron{transition:none}}.cd-list-head{padding:8px 16px;border-bottom:1px solid rgba(255,255,255,.08);font-size:11px;font-weight:700;letter-spacing:.04em;text-transform:uppercase;color:#9ca3af}
    .cd-item{display:grid;gap:4px;padding:10px 16px;border-bottom:1px solid rgba(255,255,255,.06)}.cd-item:last-child{border-bottom:0}
    .cd-item-media{display:flex;align-items:flex-start;gap:12px;min-width:0}.cd-item-body{flex:1;min-width:0;display:grid;gap:4px}
    .cd-item-thumb{flex:none;width:64px;height:64px;border-radius:10px;overflow:hidden;background:rgba(255,255,255,.07);border:1px solid rgba(255,255,255,.12)}.cd-item-thumb img{width:100%;height:100%;object-fit:cover;display:block}
    .cd-item-top{display:flex;align-items:center;gap:8px;min-width:0}.cd-item-icon{width:18px;height:18px;color:#8ccaff}.cd-item-title{flex:1;min-width:0;font-size:14px;font-weight:700;line-height:1.3;color:#fff;overflow-wrap:anywhere}.place-item .place-item-name{flex:1;min-width:0}
    .cd-item-trailing{flex:none;font-size:14px;font-weight:700;color:#fff;font-variant-numeric:tabular-nums}
    .cd-meta{display:flex;flex-wrap:wrap;align-items:center;gap:6px;font-size:12px;color:#c9d0da}.cd-detail{font-size:12px;color:#c9d0da;overflow-wrap:anywhere}
    .cd-badges.padded{display:flex;flex-wrap:wrap;gap:6px;padding:6px 16px 12px}
    .cd-badge{display:inline-flex;align-items:center;gap:3px;padding:1px 7px;border-radius:999px;background:rgba(255,255,255,.1);color:#e5e7eb;font-size:11px;font-weight:650;line-height:1.5}.cd-badge-icon{width:11px;height:11px}
    .cd-badge.positive{color:#34d399;background:rgba(52,211,153,.14)}.cd-badge.negative{color:#f87171;background:rgba(248,113,113,.14)}.cd-badge.warning{color:#f5b841;background:rgba(245,184,65,.14)}.cd-badge.accent{color:#8ccaff;background:rgba(140,202,255,.14)}
    .cd-notice{padding:0 16px 14px}.cd-notice-title{display:flex;align-items:center;gap:6px;font-size:13.5px;font-weight:700;color:#fff}.cd-notice-icon{width:16px;height:16px}.cd-notice.warning .cd-notice-icon{color:#f5b841}.cd-notice.negative .cd-notice-icon{color:#f87171}.cd-notice.positive .cd-notice-icon{color:#34d399}
    .cd-head+.cd-notice{margin-top:-8px}
    .cd-section{display:grid;gap:2px;padding:18px 16px 4px}.cd-section-title{display:flex;align-items:center;gap:6px;font-size:13px;font-weight:650;color:rgba(255,255,255,.72)}.cd-section-icon{width:15px;height:15px}.cd-section-sub{font-size:12px;color:rgba(255,255,255,.6)}
    .cd-tabs{display:flex;gap:3px;margin:12px 16px 6px;padding:3px;border-radius:9px;background:rgba(255,255,255,.1)}.cd-tab{flex:1;min-height:32px;border:0;border-radius:7px;background:transparent;color:#fff;font:inherit;font-size:13px;font-weight:600;cursor:pointer}.cd-tab[aria-selected=true]{background:rgba(255,255,255,.24)}.cd-tab:focus-visible,.cd-action:focus-visible,.cd-table-wrap:focus-visible{outline:2px solid #7cb4ff;outline-offset:2px}
    .cd-block-title{padding:12px 16px 2px;font-size:13px;font-weight:650;color:#fff}
    .cd-table-wrap{overflow-x:auto;padding:4px 0 8px}.cd-table{border-collapse:collapse;min-width:100%;font-size:13px}.cd-table th,.cd-table td{padding:7px 16px;border-bottom:1px solid rgba(255,255,255,.07);white-space:nowrap;text-align:left;font-variant-numeric:tabular-nums}.cd-table thead th{font-size:12px;font-weight:650;color:rgba(255,255,255,.62);border-bottom-color:rgba(255,255,255,.14)}.cd-table tbody th{font-weight:600;color:#fff}.cd-table tr:last-child>*{border-bottom:0}.cd-table .trailing{text-align:right}.cd-table .center{text-align:center}
    .cd-tone-positive{color:#4ade80}.cd-tone-negative{color:#fb7185}.cd-tone-warning{color:#f5b841}.cd-tone-accent{color:#7cb4ff}.cd-tone-neutral{color:rgba(255,255,255,.72)}
    .cd-line-chart{display:grid;grid-template-columns:auto 1fr;gap:4px 8px;padding:6px 16px 12px}.cd-line-chart svg{width:100%;height:auto;aspect-ratio:300/110;display:block;overflow:visible}.cd-scale{display:flex;flex-direction:column;justify-content:space-between;font-size:11px;color:rgba(255,255,255,.6);text-align:right;font-variant-numeric:tabular-nums}.cd-axis{grid-column:2;display:flex;justify-content:space-between;gap:8px;font-size:11px;color:rgba(255,255,255,.6)}
    .cd-pie{display:flex;flex-wrap:wrap;align-items:center;gap:16px;padding:8px 16px 14px}.cd-pie svg{width:118px;height:118px;flex:none;transform:rotate(0deg)}.cd-legend{display:grid;flex:1;min-width:190px;gap:5px;margin:0;padding:0;list-style:none;font-size:13px}.cd-legend li{display:grid;grid-template-columns:10px 1fr auto 40px;align-items:center;gap:8px}.cd-swatch{width:10px;height:10px;border-radius:3px}.cd-legend .pct{color:rgba(255,255,255,.62);text-align:right;font-variant-numeric:tabular-nums}
    .cd-actions{display:flex;flex-wrap:wrap;gap:8px;padding:12px 16px 14px}.cd-action{display:inline-flex;align-items:center;gap:6px;min-height:36px;padding:6px 14px;border:1px solid rgba(255,255,255,.3);border-radius:9px;background:transparent;color:#fff;font:inherit;font-size:13.5px;font-weight:600;cursor:pointer}.cd-action.prominent{border-color:#4C9DFF;background:#4C9DFF;color:#061226}.cd-action .cd-icon{width:15px;height:15px}
    #tasksPanel.views-wide{width:min(calc(100% - 24px),1440px)}.home-section{margin:0 0 14px}.home-section-heading{margin:2px 0 8px;font-size:13px}
    .home-section-toggle{display:inline-flex;align-items:center;gap:6px;min-height:32px;margin-left:-6px;padding:4px 10px 4px 6px;border:0;border-radius:8px;background:transparent;color:var(--secondary);font:inherit;font-size:13px;font-weight:650;letter-spacing:.02em;text-transform:uppercase;cursor:pointer}.home-section-toggle:hover{background:var(--surface);color:var(--text)}.home-section-toggle:focus-visible{outline:2px solid var(--accent);outline-offset:1px}
    .home-section-chevron{display:inline-flex;width:14px;height:14px;transition:transform .15s}.home-section-chevron svg{width:14px;height:14px}.home-section-toggle[aria-expanded=true] .home-section-chevron{transform:rotate(90deg)}.home-section-count{color:var(--tertiary);font-weight:500}@media(prefers-reduced-motion:reduce){.home-section-chevron{transition:none}}
    .upcoming-section .home-section-count{color:var(--secondary)}.upcoming-group{margin:0 0 12px}.upcoming-group-title{margin:4px 2px 6px;font-size:12px;font-weight:650;color:var(--secondary)}.upcoming-list{display:grid;gap:6px;margin:0;padding:0;list-style:none}
    .upcoming-row{display:flex;align-items:center;gap:10px;min-height:44px;box-sizing:border-box;padding:8px 10px 8px 12px;border:1px solid var(--line);border-radius:11px;background:var(--surface)}.upcoming-row:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
    .upcoming-text{display:grid;flex:1;gap:2px;min-width:0}.upcoming-title{font-size:14px;font-weight:600;overflow-wrap:anywhere}.upcoming-meta,.upcoming-detail{color:var(--secondary);font-size:12px;line-height:1.35;overflow-wrap:anywhere}
    #tasksPanel .upcoming-action{flex:none;min-height:34px;padding:4px 12px;font-size:13px}#tasksPanel .upcoming-action[aria-busy=true]{opacity:.55;cursor:progress}#tasksPanel .upcoming-more{min-height:34px;margin-top:6px;padding:4px 12px;font-size:13px}
    .upcoming-note{margin:0 0 10px;padding:7px 10px;border-radius:8px;background:var(--surface-2);font-size:13px;overflow-wrap:anywhere}.upcoming-empty{margin:0 0 6px;padding:4px 2px;font-size:14px}
    __AUTONOMY_WEB_STYLES__
    __HARNESS_WEB_STYLES__
    .views-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px;margin:0;padding:0;list-style:none}.view-thumb{position:relative;display:flex;flex-direction:column;box-sizing:border-box;height:196px;padding:10px;border:1px solid var(--line);border-radius:12px;background:var(--surface);overflow:hidden}.views-grid.narrow .view-thumb{height:176px}.view-thumb:hover{background:var(--surface-2)}
    .view-thumb-open{position:absolute;inset:0;z-index:1;width:100%;height:100%;margin:0;padding:0;border:0;border-radius:inherit;background:transparent;cursor:pointer}.view-thumb-open:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
    .view-thumb-body{display:flex;flex:1;flex-direction:column;min-height:0;pointer-events:none}.view-thumb-top{display:flex;align-items:center;gap:6px;min-width:0;padding:0 2px}.view-thumb-icon{width:17px;height:17px;color:var(--accent)}.view-thumb-name{flex:0 1 auto;min-width:0;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;font-size:14px;font-weight:650}.view-thumb-badge{width:13px;height:13px;color:var(--secondary)}
    .view-thumb-sub{margin-top:2px;padding:0 2px;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;font-size:12px;color:var(--secondary)}.view-thumb-note{margin-top:5px;padding:0 2px;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;font-size:11px;color:var(--secondary)}.view-thumb-note.warning{color:var(--orange)}
    .view-thumb-preview{position:relative;flex:1;min-height:0;margin-top:8px;border-radius:8px;overflow:hidden;background:linear-gradient(180deg,#21304a 0%,#1c232d 100%);pointer-events:none}.view-thumb-scale{width:166.667%;transform:scale(.6);transform-origin:0 0}
    .view-thumb-scale .cd-card{display:flex;flex-wrap:wrap;align-content:flex-start;margin:0;padding-top:10px;max-width:none;border:0;border-radius:0;background:transparent}.view-thumb-scale .cd-card>*{flex:1 1 100%;min-width:0}.view-thumb-scale .cd-card>.cd-statblock{flex:1 1 40%}.view-thumb-scale .cd-table-wrap{overflow:hidden}
    .view-thumb-preview.placeholder::before,.view-thumb-preview.placeholder::after{content:"";position:absolute;left:12px;height:9px;border-radius:5px;background:rgba(255,255,255,.08)}.view-thumb-preview.placeholder::before{top:14px;width:38%}.view-thumb-preview.placeholder::after{top:32px;width:62%}
    .view-toolbar{display:flex;flex-wrap:wrap;gap:8px;margin:0 0 10px}.view-note{margin:0 0 10px;font-size:13px}.view-card .cd-card{max-width:none}
    #viewConfirm{width:min(calc(100% - 32px),420px);padding:18px;border:1px solid var(--line);border-radius:14px;background:Canvas;color:var(--text)}#viewConfirm h2{margin:0 0 8px;font-size:17px}#viewConfirm p{margin:0 0 16px;font-size:14px;color:var(--secondary);overflow-wrap:anywhere}.confirm-buttons{display:flex;justify-content:flex-end;gap:8px}#viewConfirm::backdrop{background:rgba(0,0,0,.35)}
    .cd-lead.positive{color:#34d399}.cd-lead.negative{color:#f87171}.cd-lead.warning{color:#f5b841}.cd-lead.neutral{color:rgba(255,255,255,.75)}
    .cd-progress{padding:0 16px 14px;color:#8ccaff}.cd-progress.positive{color:#34d399}.cd-progress.negative{color:#f87171}.cd-progress.warning{color:#f5b841}.cd-progress.neutral{color:rgba(255,255,255,.75)}
    .cd-progress-top{display:flex;align-items:baseline;justify-content:space-between;gap:8px}.cd-progress-label{font-size:13px;font-weight:700}
    .cd-progress-time{font-size:15px;font-weight:700;color:#fff;font-variant-numeric:tabular-nums}
    .cd-progress-bar{position:relative;height:5px;margin:7px 0;border-radius:3px;background:rgba(255,255,255,.12);overflow:hidden}
    .cd-progress-bar>span{position:absolute;left:0;top:0;bottom:0;border-radius:3px;background:currentColor}
    .cd-progress-bar.indeterminate>span{width:35%;animation:cd-sweep 1.6s ease-in-out infinite}
    @keyframes cd-sweep{from{left:-35%}to{left:100%}}
    @media(prefers-reduced-motion:reduce){.cd-progress-bar.indeterminate>span{animation:none;width:100%;opacity:.35}}
    .cd-progress-foot{display:flex;justify-content:space-between;gap:8px;font-size:12px;color:rgba(255,255,255,.78)}.cd-progress-left{white-space:nowrap;font-variant-numeric:tabular-nums}
    .cd-foot{display:flex;flex-wrap:wrap;justify-content:space-between;gap:6px;padding:8px 16px;font-size:11px;color:#b9c0ca}.cd-attr{margin-left:auto;color:#b9c0ca;text-decoration:underline}
    .cd-fallback{padding:14px 16px;font-size:13px;white-space:pre-wrap}.cd-action-icon{width:12px;height:12px}
    @media(max-width:620px){.cd-head{padding:12px}.cd-chart-row{grid-template-columns:44px 24px 34px 32px minmax(28px,1fr) 32px;gap:6px;padding:6px 12px}.cd-stat-value{font-size:34px}}
    .place-card{position:relative;margin-top:10px;max-width:760px;min-height:390px;border:1px solid var(--line);border-radius:16px;overflow:hidden;background:#1c232d;user-select:none}
    .place-map-viewport{position:absolute;inset:0;overflow:hidden;cursor:grab;touch-action:none}.place-map-viewport:active{cursor:grabbing}
    .place-map-tiles{position:absolute;inset:0;filter:brightness(.82) contrast(1.08) saturate(.88)}
    .place-map-tile{position:absolute;width:256px;height:256px;pointer-events:none;image-rendering:auto}
    .place-map-pins{position:absolute;inset:0;pointer-events:none}
    .place-pin{position:absolute;transform:translate(-50%,-50%);display:inline-flex;align-items:center;gap:4px;padding:3px 8px 3px 4px;border-radius:999px;background:rgba(20,24,30,.88);border:1px solid rgba(255,255,255,.18);color:#fff;font-size:11.5px;font-weight:700;white-space:nowrap;cursor:pointer;pointer-events:auto;box-shadow:0 3px 10px rgba(0,0,0,.4)}
    .place-pin.selected{background:#e04f44;border-color:#fff;z-index:2}.place-pin-dot{display:grid;place-items:center;width:18px;height:18px;border-radius:50%;background:#e04f44;color:#fff;font-size:10px}
    .place-pin.selected .place-pin-dot{background:#fff;color:#e04f44}.place-pin-dot svg{width:11px;height:11px}.place-pin-label{max-width:130px;overflow:hidden;text-overflow:ellipsis}
    .place-list{position:relative;z-index:3;width:min(305px,calc(100% - 24px));max-height:360px;overflow-y:auto;margin:12px;border:1px solid rgba(255,255,255,.12);border-radius:13px;background:rgba(24,26,31,.92);backdrop-filter:blur(16px);-webkit-backdrop-filter:blur(16px);color:#f3f4f6;box-shadow:0 8px 28px rgba(0,0,0,.42)}
    .place-list-head{padding:8px 12px;border-bottom:1px solid rgba(255,255,255,.08);font-size:11px;font-weight:700;letter-spacing:.04em;text-transform:uppercase;color:#9ca3af}
    .place-item{display:grid;gap:4px;padding:10px 12px;border-bottom:1px solid rgba(255,255,255,.08);cursor:pointer}.place-item:last-child{border-bottom:0}.place-item:hover,.place-item.selected{background:rgba(255,255,255,.07)}
    .place-item-name{font-size:14px;font-weight:700;color:#fff;line-height:1.3}
    .place-item-meta{display:flex;flex-wrap:wrap;align-items:center;gap:4px;font-size:12px;color:#9ca3af}
    .place-item-addr{font-size:11.5px;color:#9ca3af;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .place-item-actions{display:flex;flex-wrap:wrap;gap:6px;margin-top:3px}
    .place-action{display:inline-flex;align-items:center;gap:4px;padding:3px 9px;border-radius:999px;background:rgba(255,255,255,.1);color:#e5e7eb;font-size:11.5px;font-weight:600;text-decoration:none}
    .place-action:hover{background:rgba(255,255,255,.18);color:#fff}
    .place-zoom{position:absolute;top:12px;right:12px;z-index:3;display:flex;flex-direction:column;overflow:hidden;border:1px solid rgba(255,255,255,.14);border-radius:9px;background:rgba(24,26,31,.9);backdrop-filter:blur(12px)}
    .place-zoom button{width:32px;height:32px;border:0;background:transparent;color:#fff;font-size:16px;font-weight:700;cursor:pointer}.place-zoom button+button{border-top:1px solid rgba(255,255,255,.12)}.place-zoom button:hover{background:rgba(255,255,255,.12)}
    .place-attr{position:absolute;right:10px;bottom:8px;z-index:3;padding:2px 7px;border-radius:999px;background:rgba(15,17,21,.78);color:#9ca3af;font-size:10px;text-decoration:none}
    @media(max-width:620px){.place-card{display:flex;flex-direction:column;min-height:460px}.place-map-viewport{position:relative;height:220px;flex:none}.place-list{width:auto;max-height:240px;margin:8px}}
    .place-card.stacked{display:flex;flex-direction:column;min-height:0}.place-card.stacked .place-map-viewport{position:relative;height:220px;flex:none}.place-card.stacked .place-list{width:auto;max-height:none;margin:8px}
    .personal-mascot-header{display:flex;align-items:center;gap:10px;padding:8px 16px 0;min-height:44px;flex-wrap:wrap}
    .personal-mascot-header canvas{width:40px;height:40px;flex:none}.personal-mascot-header label{display:flex;align-items:center;gap:6px;margin-left:auto;font-size:12px;color:var(--secondary)}
    #personalMascotError{flex-basis:100%;color:var(--orange);font-size:12px;overflow-wrap:anywhere}#personalMascotError:empty{display:none}
    </style></head><body>
    <section id="pair"><h2>Pair Cantrip Remote</h2><p class="muted">Paste the token from Cantrip Settings. It stays in this browser only.</p>
    <div id="pairControls"><input id="token" class="grow" type="password" placeholder="Pairing token" autocomplete="off"><button id="pairButton" class="control primary">Connect</button></div><p id="pairError" class="muted"></p></section>
    <main id="app" class="hidden"><aside id="sessionSidebar" class="hidden" aria-labelledby="sessionSidebarTitle"><div id="sessionSidebarHeader"><strong id="sessionSidebarTitle">Tabs</strong></div></aside><header class="workspace">
    <div id="personalMascotHeader" class="personal-mascot-header hidden"><canvas id="personalMascotCanvas" width="80" height="80" aria-hidden="true"></canvas><span id="hostMascotName">Cantrip Home</span><select id="hostMascotSelect" aria-label="Active mascot" style="display:none;max-width:150px"></select><button id="hostMascotRenameBtn" type="button" style="display:none;font-size:12px;padding:3px 8px">Rename</button><button id="hostMascotGenerateBtn" type="button" style="display:none;font-size:12px;padding:3px 8px">Generate</button><button id="hostMascotImportBtn" type="button" style="display:none;font-size:12px;padding:3px 8px">Import</button><input id="hostMascotImportInput" type="file" accept="image/*" style="display:none"><label><input id="personalMascotEnabled" type="checkbox">Personal mascot</label><div id="personalMascotError" role="status"></div></div>
    <div class="prompt-row"><input id="draft" type="text" placeholder="How can I help you?" autocomplete="off" role="combobox" aria-autocomplete="list" aria-haspopup="listbox" aria-expanded="false" aria-controls="slashList"><div id="slashPopover" class="slash-popover hidden"><div id="slashList" role="listbox" aria-label="Commands"></div><div id="slashLoading" class="slash-info hidden"><span class="spinner" aria-hidden="true"></span>Loading commands…</div><div id="slashInfo" class="slash-info hidden"></div></div><div id="slashStatus" class="sr-only" role="status" aria-live="polite"></div><div id="mentionPopover" class="slash-popover hidden"><div id="mentionList" role="listbox" aria-label="Tab suggestions"></div><div id="mentionInfo" class="slash-info hidden"></div></div><div id="mentionStatus" class="sr-only" role="status" aria-live="polite"></div><button id="locationButton" class="round" aria-haspopup="dialog" aria-label="Location sharing is off" title="Location: Off. Share this device's location with your messages"><svg class="location-icon" width="15" height="15" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round" aria-hidden="true"><path d="M14.5 1.5 1.5 7l5.5 2 2 5.5z"/></svg></button><button id="resume" class="control quiet hidden">Resume</button><button id="stop" class="round danger hidden" title="Stop" aria-label="Stop">■</button><button id="send" class="round primary" title="Send" aria-label="Send">↑</button></div>
    <button id="connectSuggestion" class="control hidden" type="button">Connect Linear</button>
    <div id="mentionChips" class="mention-chips" role="list" aria-label="Mentioned tabs"></div>
    <div id="replyBanner" class="reply-banner hidden" role="status"><div class="reply-banner-body"><span id="replyBannerHead" class="reply-banner-head"></span><span id="replyBannerExcerpt" class="reply-banner-excerpt"></span></div><button id="replyCancel" type="button" class="control quiet" aria-label="Cancel reply" title="Cancel reply">×</button></div>
    <div class="tools"><nav id="sessions" aria-label="Remote sessions"></nav><button id="newSection" class="round hidden" title="New section" aria-label="New section"><svg width="15" height="15" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" aria-hidden="true"><path d="M1.5 4.5v8a1 1 0 0 0 1 1h11a1 1 0 0 0 1-1V6a1 1 0 0 0-1-1H8L6.5 3.5h-4a1 1 0 0 0-1 1z"/><path d="M8 7.5v4M6 9.5h4"/></svg></button><button id="newSession" class="round" title="New remote session" aria-label="New remote session">+</button><a id="openFamiliarWeb" class="control quiet" href="/familiar" style="text-decoration:none" title="Open Familiar Atmosphere">✦ Familiar</a>    <button id="homeTasks" class="control quiet hidden" aria-haspopup="dialog" title="Cantrip Home tasks">Tasks</button><button id="homeEfficiency" class="control quiet" aria-haspopup="dialog" title="Harness Efficiency & Deterministic Evals">Efficiency</button><button id="homeArtifacts" class="control quiet hidden" aria-haspopup="dialog" title="Cantrip Home artifacts">Artifacts</button><button id="homeBackground" class="control quiet hidden" aria-haspopup="dialog" title="Cantrip Home background runs">Background</button>    <button id="homeStartFresh" class="control quiet hidden" title="Keep Home's messages, but don't send them to the model">Start Fresh</button><button id="tabSandboxPill" class="control quiet sandbox-pill hidden" title="Seatbelt Sandbox">🛡 Off</button><button id="toggleInspector" class="control quiet" title="Toggle Inspector" aria-expanded="false">Inspector</button><span class="tools-spacer"></span>
    <select id="mode" aria-label="Delivery override"><option value="auto">Auto</option><option value="queue">Queue</option><option value="interrupt">Redirect</option><option value="inject">Inject</option></select>
    <span class="connection"><span class="connection-dot"></span><span class="connection-label">Connected</span></span><button id="forget" class="control quiet">Unpair</button></div>
    <div id="sessionProgress" class="run-status hidden" role="status" aria-live="polite" aria-atomic="true"><span id="sessionProgressText"></span></div><div id="waitingBanner" class="waiting-banner hidden" role="status" aria-live="polite"></div>
    <div id="sessionEnvironment" class="run-status environment-line hidden"></div>
    <section id="homeInputs" class="home-inputs hidden" aria-labelledby="homeInputsTitle"><h2 id="homeInputsTitle" tabindex="-1">Cantrip Home needs your input</h2><div id="homeInputCards"></div></section><div id="homeInputsStatus" class="sr-only" role="status" aria-live="polite"></div></header>
    <div id="uiUpdateStatus" class="muted" role="status" aria-live="polite"></div><div id="actionError" role="alert"></div><button id="inputBanner" class="control hidden">Your input is needed</button><div id="historyError" role="alert"></div><div id="olderHistory" class="older-history hidden" data-state="idle"><span class="spinner" aria-hidden="true"></span><span id="olderHistoryText" role="status" aria-live="polite"></span><button id="olderMessages" class="control hidden" aria-label="Retry loading older messages">Retry</button><button id="olderHistoryReader" class="sr-only" tabindex="-1">Load older messages</button></div>    <section id="messages"></section><section id="liveSubagents" class="live-subagents hidden" aria-label="Running subagents"></section></main><aside id="activityInspector" class="activity-inspector hidden" aria-label="Inspector"></aside>
    <dialog id="inputEditor" aria-labelledby="inputTitle"><strong id="inputTitle">Secure Input</strong>
    <p class="muted">Only passwords and passphrases belong here. Questions and other actions appear in chat.</p>
    <div id="inputError" role="alert"></div><div id="inputCards"></div>
    <div class="tab-actions"><button id="inputReload" class="control">Reload</button><button id="inputDone" class="control">Done</button></div></dialog>
    <dialog id="tabEditor" aria-labelledby="tabEditorTitle"><form id="tabForm">
    <strong id="tabEditorTitle">Tab settings</strong><label>Tab name<input id="tabName" autocomplete="off"></label>
    <span class="muted">Up to 80 characters. Leave blank for the automatic name.</span>
    <label><input id="tabLocked" type="checkbox"> Lock tab against closing or clearing</label>
    <label id="tabMergeIdleLabel"><input id="tabMergeIdle" type="checkbox"> Merge child tabs only when this tab is idle</label>
    <label id="tabSectionLabel" class="hidden">Section<select id="tabSection"></select></label><input id="tabNewSection" class="hidden" maxlength="40" autocomplete="off" placeholder="New section name" aria-label="New section name">
    <button id="tabModelSettings" type="button" class="control">Model Settings</button><button id="tabStartFresh" type="button" class="control" title="Keep this tab's messages, but don't send them to the model">Start Fresh</button><button id="tabMacAccess" type="button" class="control">Mac Permissions &amp; View Mac</button><button id="tabMCP" type="button" class="control">Connectors</button><button id="tabBackends" type="button" class="control">Backends</button><button id="tabPolicy" type="button" class="control">Agent Policy</button><button id="tabSkills" type="button" class="control">Skills &amp; Rules</button><button id="tabSecrets" type="button" class="control">Secrets</button><button id="tabMacSettings" type="button" class="control hidden" aria-haspopup="dialog">Mac Settings</button>
    <label id="tabDeviceLabel" class="hidden">Runs on<select id="tabDevice"></select></label><p id="tabDeviceNote" class="muted hidden"></p><div id="tabMoveControls" class="tab-actions hidden"><button id="tabMoveEarlier" type="button" class="control">Move earlier</button><button id="tabMoveLater" type="button" class="control">Move later</button></div>
    <div id="tabError" role="alert"></div><div class="tab-actions"><button id="tabCancel" type="button" class="control">Cancel</button><button id="tabSave" type="submit" class="control primary">Save</button></div>
    </form></dialog>
    <dialog id="locationEditor" aria-labelledby="locationTitle"><form method="dialog">
    <strong id="locationTitle">Location</strong>
    <label class="location-row"><input id="locationShare" type="checkbox"><span>Share this device's location with my messages</span></label>
    <label class="location-row"><input id="locationPrecise" type="checkbox"><span>Precise location</span></label>
    <p class="muted">Off by default. While on, each message you send carries this device's location (rounded to about 1 km, or exact with Precise) and time zone, so weather and "near me" answers are for where you are. It goes only to your Mac over this paired connection and isn't saved to Cantrip's memory. While off, weather uses the Mac's location, and Cantrip asks where you are before it looks for food, rides or places near you.</p>
    <p id="locationStatus" class="muted" role="status" aria-live="polite"></p>
    <div class="tab-actions"><button id="locationDone" type="submit" class="control primary">Done</button></div>
    </form></dialog>
    <dialog id="sectionEditor" aria-labelledby="sectionEditorTitle"><form id="sectionForm">
    <strong id="sectionEditorTitle">Section</strong><label>Name<input id="sectionName" maxlength="40" autocomplete="off"></label>
    <div id="sectionActions" class="tab-actions"><button id="sectionNewTab" type="button" class="control">New Tab Here</button><button id="sectionUp" type="button" class="control">Move Up</button><button id="sectionDown" type="button" class="control">Move Down</button><button id="sectionDelete" type="button" class="control">Delete Section</button></div>
    <span id="sectionNote" class="muted" role="status" aria-live="polite"></span><div id="sectionError" role="alert"></div>
    <div class="tab-actions"><button id="sectionCancel" type="button" class="control">Cancel</button><button id="sectionSave" type="submit" class="control primary">Save</button></div>
    </form></dialog>
    <dialog id="modelEditor" aria-labelledby="modelTitle"><form id="modelForm">
    <strong id="modelTitle">Tab Settings</strong><span id="modelTabTitle"></span>
    <label id="modelBackendLabel" class="hidden">Backend<select id="modelBackend" aria-describedby="modelBackendNote"></select></label><span id="modelBackendNote" class="muted hidden" role="status"></span>
    <label><input id="modelDefaults" type="checkbox">Use Mac defaults</label><span id="modelRouting" class="muted hidden" role="status"></span>
    <label>Model<select id="modelChoice"></select></label><label>Effort<select id="modelEffort"></select></label>
    <label>Context window<select id="modelContext"></select></label><span id="modelBudget" class="muted"></span>
    <p class="muted">Only this tab changes. Save while idle; the next prompt uses the new settings and continues the same conversation. Long context may cost more.</p>
    <div id="modelError" role="alert"></div>__HARNESS_SANDBOX_HTML__
    <fieldset id="fallbackBox" class="hidden"><legend>Usage limit fallbacks (all tabs)</legend>
    <span class="muted">When a backend hits its usage limit, the task continues on the first backup here that isn't at its limit too.</span>
    <ol id="fallbackList" class="fallback-list"></ol><label>Add a backup<select id="fallbackAdd"></select></label>
    <span id="fallbackStatus" class="muted"></span><button id="fallbackReset" type="button" class="control hidden">Try every backend again</button>
    <div id="fallbackError" role="alert"></div></fieldset>
    <fieldset id="tierBox" class="hidden"><legend>Model tiers (all tabs)</legend>
    <span class="muted">Fast, Standard and Deep run each backend's first model here that it offers and that isn't at its own usage limit, so a run keeps its level on a backup. Changes save right away.</span>
    <label>Backend<select id="tierBackend"></select></label><div id="tierCells"></div>
    <button id="tierResetAll" type="button" class="control">Reset every tier</button><div id="tierError" role="alert"></div></fieldset><div class="tab-actions">
    <button id="modelReload" type="button" class="control">Reload settings</button><button id="modelRefresh" type="button" class="control">Refresh models</button>
    <button id="modelCancel" type="button" class="control">Cancel</button><button id="modelSave" type="submit" class="control primary">Save</button>
    </div></form></dialog>
    <dialog id="browserViewer" aria-labelledby="browserViewerTitle"><div class="browser-top"><span id="browserViewerTitle">Agent Chrome</span><button id="browserViewerClose" class="control">Close</button></div>
    <img id="browserViewerImage" alt="Live view of the agent browser"><div id="browserViewerError" role="status"></div></dialog>__HARNESS_EFFICIENCY_HTML__
    <dialog id="backendsEditor" aria-labelledby="backendsTitle"><div class="tasks-bar"><strong id="backendsTitle" class="grow">Backends</strong><button id="backendsCheck" type="button" class="control" aria-label="Check every backend now">Check now</button><button id="backendsDone" type="button" class="control">Done</button></div>
    <p class="muted">Whether each agent CLI on the Mac is installed and signed in. Cantrip skips a signed-out backend and runs your backups instead.</p><div id="backendsError" role="alert"></div><div id="backendsStatus" class="muted" role="status" aria-live="polite"></div><div id="backendsList"></div></dialog>
    <dialog id="mcpEditor" aria-labelledby="mcpTitle"><div class="tasks-bar"><strong id="mcpTitle" class="grow">Connectors</strong><button id="mcpDone" type="button" class="control">Done</button></div>
    <div id="mcpError" role="alert"></div><div id="connectorNav"></div><div id="mcpList"></div></dialog>
    <dialog id="policyEditor" aria-labelledby="policyTitle"><div class="tasks-bar"><strong id="policyTitle" class="grow">Agent Policy</strong><button id="policyReload" type="button" class="control">Reload</button><button id="policyDone" type="button" class="control">Done</button></div>
    <p class="muted">Every tab, child tab and Home run checks each tool call against these rules on every backend. Deny beats ask, and ask beats allow. Anything no rule covers runs when Act on my behalf is on and asks when it's off.</p>
    <label><input id="policyEnabled" type="checkbox"> Check every tab against the policy</label><span id="policyFile" class="muted"></span><div class="tab-actions" style="margin:6px 0"><button id="policySandboxTestBtn" type="button" class="control">Run Seatbelt Sandbox Test</button><span id="policySandboxOut" class="muted"></span></div>
    <div id="policyError" role="alert"></div><div id="policyRules"></div>
    <details id="policyAddBox"><summary>Add a rule</summary><form id="policyAdd">
    <label>ID<input id="policyAddID" maxlength="60" autocomplete="off" placeholder="no-release-on-fridays"></label>
    <label>Effect<select id="policyAddEffect"><option value="deny">Deny</option><option value="ask">Ask first</option><option value="allow">Allow</option></select></label>
    <label>Reason (shown to the agent and on approval cards)<input id="policyAddReason" maxlength="300" autocomplete="off"></label>
    <label>Commands, one per line (git push, re:regex, @cantrip-restart)<textarea id="policyAddCommands"></textarea></label>
    <label>Paths, one per line ($WORKTREE, $PROJECT, $TMP, ~)<textarea id="policyAddPaths"></textarea></label>
    <label>MCP tools, one per line (server/tool, server/*)<textarea id="policyAddMCP"></textarea></label>
    <label>Hours, one per line (21:45-22:50)<textarea id="policyAddHours"></textarea></label>
    <label>Only in repositories, one per line<textarea id="policyAddRepos"></textarea></label>
    <div class="tab-actions"><button id="policyAddSave" type="submit" class="control primary">Add Rule</button></div></form></details>
    <section id="privacyGate" class="privacy-gate hidden" aria-labelledby="privacyGateTitle"><h3 id="privacyGateTitle">Privacy Gate</h3>
    <p class="muted">Decides where each Home chat message and scheduled Home task runs: on your own model server, in the cloud, or only after you approve it.</p>
    <div class="privacy-controls"><label><input id="privacyGateEnabled" type="checkbox" data-focus-key="enabled"> On</label><label>Mode <select id="privacyMode" data-focus-key="mode"><option value="observe">Observe</option><option value="enforce">Enforce</option></select></label></div>
    <p class="muted">Observe records what it would do and changes nothing. Enforce routes runs and removes private tools from cloud runs.</p><div id="privacyGateError" role="alert"></div>
    <h4>Classifier</h4><div class="privacy-classifier"><span id="privacyClassifier"></span><button id="privacyTest" type="button" class="control" data-focus-key="test">Test connection</button></div>
    <div id="privacyTestResult" class="muted" role="status" aria-live="polite"></div><p id="privacyLog" class="muted"></p>
    <h4>Routes</h4><div class="privacy-route"><label for="privacyChatRoute">Home chat</label><select id="privacyChatRoute" data-focus-key="chat"></select></div><div id="privacyTasks"></div>
    <h4>Rules</h4><p class="muted">The first rule that's on and matches decides; the classifier decides the rest, and requests a “Classifier decides” rule matches.</p><div id="privacyRules"></div></section>
    <details><summary id="policyConflictsTitle">Imported rules a stricter rule overrides</summary><div id="policyConflicts"></div></details>
    <details><summary>Imported from each CLI</summary><div id="policyImports"></div></details>
    <details id="policyJSONBox"><summary>Edit the whole policy as JSON</summary><textarea id="policyJSON" spellcheck="false" aria-label="Policy JSON"></textarea>
    <div class="tab-actions"><button id="policyJSONSave" type="button" class="control primary">Save JSON</button></div></details></dialog>
    <dialog id="skillsEditor" aria-labelledby="skillsTitle"><div class="tasks-bar"><strong id="skillsTitle" class="grow">Skills &amp; Rules</strong><button id="skillsSync" type="button" class="control">Relink</button><button id="skillsDone" type="button" class="control">Done</button></div>
    <p class="muted">Cantrip keeps one skills library and gives every backend the same skills and folder rules. Edit skills on the Mac (<code>cantrip skills edit NAME</code>).</p><div id="skillsError" role="alert"></div><div id="skillsStatus" role="status" class="muted"></div><div id="skillsList"></div></dialog>
    <dialog id="secretsEditor" aria-labelledby="secretsTitle"><div class="tasks-bar"><strong id="secretsTitle" class="grow">Secrets</strong><button id="secretsSync" type="button" class="control primary">Unlock on the Mac &amp; Sync</button><button id="secretsDone" type="button" class="control">Done</button></div>
    <p class="muted">Commands on the Mac get these through <code>cantrip secret run</code>. Only names are shown here; values never leave the Mac. Syncing shows a Bitwarden password dialog on the Mac.</p><p id="secretsStatus" role="status"></p><div id="secretsError" role="alert"></div><div id="secretsList"></div></dialog>
    <dialog id="macSettingsEditor" aria-labelledby="macSettingsTitle"><div class="settings-top"><div class="tasks-bar"><strong id="macSettingsTitle" class="grow">Mac Settings</strong><button id="macSettingsReload" type="button" class="control">Reload</button><button id="macSettingsDone" type="button" class="control">Done</button></div>
    <div id="macSettingsPending" class="settings-pending hidden" role="group" aria-label="A change waiting to be kept"><span id="macSettingsPendingText" class="grow"></span><button id="macSettingsKeep" type="button" class="control primary">Keep</button><button id="macSettingsUndo" type="button" class="control">Undo</button></div>
    <div id="macSettingsError" class="settings-problem" role="alert"></div></div>
    <p class="muted">The same settings Cantrip shows on the Mac and on every paired device. Changes save as you make them. Model tiers, backups, MCP servers, skills, the agent policy and secrets have their own screens.</p>
    <div id="macSettingsStatus" class="sr-only" role="status" aria-live="polite"></div><div id="macSettingsBody"></div></dialog>
    <dialog id="desktopEditor" aria-labelledby="desktopTitle"><strong id="desktopTitle">Mac Permissions &amp; View Mac</strong>
    <p class="muted">Start viewing explicitly. The Mac must first allow paired clients in Cantrip settings. Screen frames and typed text stay out of chat, files and AI models. Protected dialogs may be unavailable. Phone Face ID does not authorize macOS dialogs.</p>
    <div id="desktopError" role="alert"></div><div class="tab-actions">
    <label><input id="desktopControl" type="checkbox">Keyboard and pointer control</label>
    <button id="desktopStart" class="control">Start View Mac</button><button id="desktopEnd" class="control">End View</button>
    <button id="desktopReload" class="control">Refresh permissions</button><button id="desktopDone" class="control">Done</button></div>
    <div id="desktopLive" class="hidden">
    <p class="muted">Five-minute maximum; disconnects expire after 60 seconds. The paired connection carries the viewing key: use a trusted HTTPS endpoint. Frames refresh about once per second.</p>
    <div class="tab-actions"><select id="desktopDisplay" aria-label="Display"></select>
    <select id="desktopZoom" aria-label="Zoom"><option value="1">1x</option><option value="2">2x</option><option value="3">3x</option></select>
    <select id="desktopClick" aria-label="Tap action"><option value="click">Click</option><option value="rightClick">Right click</option><option value="doubleClick">Double click</option></select></div>
    <div id="desktopViewport"><img id="desktopImage" alt="Live Mac screen. Press Enter to click the center when control is enabled." tabindex="0"></div>
    <div id="desktopInput"><label>Type into the focused Mac field<input id="desktopText" type="password" maxlength="4096" autocomplete="off"></label>
    <div class="tab-actions"><button id="desktopSend" class="control">Send Text</button><button id="desktopReturn" class="control">Return</button>
    <button id="desktopTab" class="control">Tab</button><button id="desktopEscape" class="control">Escape</button><button id="desktopDelete" class="control">Delete</button>
    <button id="desktopUp" class="control">Scroll up</button><button id="desktopDown" class="control">Scroll down</button></div></div></div>
    <div id="desktopPermissions"></div></dialog>
    <dialog id="privateEditor" aria-labelledby="privateTitle"><form id="privateForm">
    <strong id="privateTitle">Private Local Settings</strong>
    <p class="muted">Local means self-hosted, not limited to the Cantrip Mac. Your self-hosted server may run on another machine. This permanent tab stays saved on the Mac and accessible through paired Remote clients. No cloud fallback, shell, shared memory, push summaries or automatic external content.</p>
    <label>Server API<select id="privateAPI" aria-label="Server API"><option value="ollama">Ollama</option><option value="openai">__PRIVATE_OPENAI_LABEL__</option></select></label>
    <label><span id="privateURLLabel">Self-hosted Ollama server URL</span><input id="privateURL" type="url" required autocomplete="off" aria-labelledby="privateURLLabel"></label>
    <label>Installed model<input id="privateModel" required autocomplete="off" list="privateModels"></label><datalist id="privateModels"></datalist>
    <label>Context tokens<input id="privateContext" type="number" min="512" max="131072" step="1" required></label>
    <label>System prompt<textarea id="privatePrompt" maxlength="8000" rows="4"></textarea></label>
    <p class="muted">Use your own server's HTTPS URL, including LAN or Tailscale hostnames and reverse-proxy base paths. HTTP is allowed only on loopback. Install models on that server. Context depends on its model and RAM; for OpenAI-compatible servers, context size is set on the server. Saved history is not unlimited model context. Save while idle.</p>
    <fieldset id="privateTools" hidden><legend>Read-only tools</legend>
    <label class="private-check"><input id="privateToolsOn" type="checkbox"> Let Private Local use read-only tools</label>
    <p class="muted">Private Local can look things up with the read-only tools of Cantrip&#39;s MCP servers: search, read, list and status, never send, create, change, delete or run. Tools run on the Mac; results go only to your self-hosted model, never to a cloud model. A service server (shown with its address) sends your query to that service, as it does from other tabs. Passwords, browser, file, form and build servers are never offered. Turning tools on starts this tab fresh: earlier messages stay visible but aren't sent to the model.</p>
    <div id="privateToolServers" aria-live="polite"></div><button id="privateToolsRefresh" type="button" class="control">Refresh tools</button></fieldset>
    <div id="privateError" role="alert"></div><div class="tab-actions">
    <button id="privateReload" type="button" class="control">Reload settings</button><button id="privateRefresh" type="button" class="control">Load server models</button>
    <button id="privateCancel" type="button" class="control">Cancel</button><button id="privateSave" type="submit" class="control primary">Save</button>
    </div></form></dialog>
    <dialog id="promptReader" aria-labelledby="promptTitle"><strong id="promptTitle">Full prompt</strong>
    <pre id="promptPage"></pre><div class="tab-actions"><button id="promptPrevious" class="control">Previous</button><span id="promptNumber"></span><button id="promptNext" class="control">Next</button><button id="promptDownload" class="control">Download all</button><button id="promptDone" class="control">Done</button></div></dialog>
    <dialog id="threadView" aria-labelledby="threadTitle"><div class="thread-bar"><div class="thread-heading"><strong id="threadTitle">Thread</strong><span id="threadCount"></span></div><button id="threadClose" type="button" aria-label="Close thread">✕</button></div><div id="threadBody"></div></dialog>
    <dialog id="tasksPanel" aria-labelledby="tasksTitle"><div class="tasks-bar"><button id="tasksBack" type="button" class="control hidden" aria-label="Back to tasks">‹ Tasks</button><strong id="tasksTitle" class="grow" tabindex="-1">Tasks</strong><button id="tasksDone" type="button" class="control">Done</button></div>
    <div id="tasksError" role="alert"></div><input id="tasksSearch" class="hidden" type="search" autocomplete="off" aria-label="Search records"><div id="tasksBody"></div><div id="tasksStatus" class="sr-only" role="status" aria-live="polite"></div></dialog>
    <dialog id="viewConfirm" aria-labelledby="viewConfirmTitle" aria-describedby="viewConfirmMessage"><form method="dialog"><h2 id="viewConfirmTitle"></h2><p id="viewConfirmMessage"></p><div class="confirm-buttons"><button id="viewConfirmCancel" value="cancel" class="control">Cancel</button><button id="viewConfirmGo" value="go" class="control primary">Go</button></div></form></dialog>
    <dialog id="backgroundPanel" aria-labelledby="backgroundTitle"><div class="tasks-bar"><button id="backgroundBack" type="button" class="control hidden" aria-label="Back to background runs">‹ Background</button><strong id="backgroundTitle" class="grow" tabindex="-1">Background</strong><button id="backgroundLog" type="button" class="control">Full Log</button><button id="backgroundDone" type="button" class="control">Done</button></div><div id="backgroundError" role="alert"></div><div id="backgroundBody"></div></dialog>
    <dialog id="artifactsPanel" aria-labelledby="artifactsTitle"><div class="tasks-bar"><strong id="artifactsTitle" class="grow" tabindex="-1">Artifacts</strong><button id="artifactsCreate" type="button" class="control">Create in Chat</button><button id="artifactsDone" type="button" class="control">Done</button></div><div id="artifactsError" role="alert"></div><div id="artifactsBody"></div><div id="artifactsStatus" class="sr-only" role="status" aria-live="polite"></div></dialog>
    <dialog id="imageViewer" aria-labelledby="imageViewerTitle"><div class="viewer-bar"><strong id="imageViewerTitle" class="grow">Preview</strong><button id="imageCopy" type="button" class="control" disabled>Copy</button><button id="imageZoom" type="button" class="control" aria-pressed="false">Actual size</button><button id="imageRetry" type="button" class="control hidden">Retry</button><button id="imageDone" type="button" class="control">Done</button></div>
    <div id="imageStage"><img id="imageFull" alt=""><p id="imageStatus" role="status" aria-live="polite"></p></div></dialog>
    <script>
    const $=id=>document.getElementById(id);let token=localStorage.cantripToken||"",tokenHandoff=null,selected=null,timer=null,renderedSession=null,renderedPayload="",followOutput=true,suppressScroll=false;const expanded=new Set();
    const uiRevision="__CANTRIP_UI_REVISION__",uiReloadStorageKey="cantrip.uiReload.v1";
    let pendingUIRevision=null,blockedUIRevision=null,uiReloadTimer=null,uiNavigationTimer=null,uiReloading=false,uiNavigating=false,uiRestoreFailed=false,uiActiveWrites=0,uiLastInteraction=0,uiComposing=false,uiMutationWarning="";
    function scheduleUIReload(){if(uiReloadTimer)clearTimeout(uiReloadTimer);uiReloadTimer=null;
      if(pendingUIRevision&&pendingUIRevision!==blockedUIRevision&&!uiReloading&&!uiRestoreFailed&&!document.hidden)uiReloadTimer=setTimeout(reloadUpdatedUI,1000)}
    function observeUIRevision(revision){
      const previous=pendingUIRevision;
      pendingUIRevision=typeof revision==="string"&&/^[a-f0-9]{64}$/.test(revision)&&revision!==uiRevision?revision:null;
      if(!uiRestoreFailed){
        if(pendingUIRevision&&pendingUIRevision!==blockedUIRevision)$("uiUpdateStatus").textContent="Remote update ready. Refreshing automatically when it is safe...";
        else if(previous&&!pendingUIRevision&&!blockedUIRevision)$("uiUpdateStatus").textContent="";
      }
      scheduleUIReload();
    }
    function canReloadUI(){return Boolean(token&&!document.hidden&&!uiRestoreFailed&&!uiNavigating&&!uiComposing&&!uiActiveWrites&&!refreshTask&&!loadingHistory
      &&!movingTab&&!draggedTabID&&!chatInputSaving&&!$("send").disabled&&!document.querySelector("dialog[open]")
      &&!Array.from(document.querySelectorAll(".insp-approval input")).some(field=>field.value)&&Date.now()-uiLastInteraction>=2000&&followOutput&&document.documentElement.dataset.cantripConnected==="true")}
    async function uiStateOwner(value){const bytes=await crypto.subtle.digest("SHA-256",new TextEncoder().encode(value));
      return Array.from(new Uint8Array(bytes),byte=>byte.toString(16).padStart(2,"0")).join("")}
    function captureUIState(owner,revision){const drafts=new Map(tabDrafts);if(selected)drafts.set(selected,$("draft").value);
      const reply=chatInputReply?.sessionID===selected&&chatInputReply.token===token?{id:chatInputReply.id,sessionID:selected}:null;
      return {schema:1,owner,revision,selected,drafts:[...drafts],mentions:typeof tabMentionLists==="undefined"?[]:[...tabMentionLists],mode:$("mode").value,reply,
        error:uiMutationWarning||$("actionError").textContent,focus:document.activeElement===$("draft"),
        selectionStart:$("draft").selectionStart,selectionEnd:$("draft").selectionEnd};
    }
    function navigateUpdatedUI(){location.replace(location.href)}
    function pauseUIReload(revision,error){
      if(uiNavigationTimer)clearTimeout(uiNavigationTimer);uiNavigationTimer=null;
      if(uiNavigating){window.stop();
        try{sessionStorage.removeItem(uiReloadStorageKey)}catch(storageError){uiRestoreFailed=true;error=new Error(`${error.message}; saved draft cleanup failed: ${storageError.message}`)}
      }
      uiNavigating=false;uiReloading=false;blockedUIRevision=revision;$("app").inert=false;
      $("uiUpdateStatus").textContent=`Automatic refresh paused: ${error.message}. Your current drafts have not been cleared.`;
      scheduleRefresh();
    }
    async function reloadUpdatedUI(){
      uiReloadTimer=null;
      if(!pendingUIRevision||pendingUIRevision===blockedUIRevision||uiReloading)return;
      if(!canReloadUI()){scheduleUIReload();return}
      const requestToken=token,revision=pendingUIRevision;uiReloading=true;
      try{const owner=await uiStateOwner(requestToken);
        if(token!==requestToken||pendingUIRevision!==revision||!canReloadUI()){uiReloading=false;scheduleUIReload();return}
        // Persist only ordinary composer drafts, never secure fields, credentials or transcript data.
        sessionStorage.setItem(uiReloadStorageKey,JSON.stringify(captureUIState(owner,revision)));
        uiNavigating=true;$("app").inert=true;$("uiUpdateStatus").textContent="Updating Remote...";
        if(timer)clearTimeout(timer);timer=null;
        uiNavigationTimer=setTimeout(()=>pauseUIReload(revision,new Error("The updated interface did not load in time")),20000);
        navigateUpdatedUI();
      }catch(error){pauseUIReload(revision,error)}
    }
    async function restoreUIState(){
      try{const raw=sessionStorage.getItem(uiReloadStorageKey);if(!raw)return;
        const state=JSON.parse(raw),requestToken=token;
        if(!requestToken){sessionStorage.removeItem(uiReloadStorageKey);return}
        const owner=await uiStateOwner(requestToken);
        if(token!==requestToken)return;
        if(state.owner!==owner){sessionStorage.removeItem(uiReloadStorageKey);return}
        if(state.schema!==1||typeof state.revision!=="string"||(state.selected!==null&&typeof state.selected!=="string")
          ||!Array.isArray(state.drafts)||!state.drafts.every(item=>Array.isArray(item)&&item.length===2&&item.every(value=>typeof value==="string"))
          ||!["auto","queue","interrupt","inject"].includes(state.mode)||typeof state.error!=="string"
          ||(state.reply!==null&&(!state.reply||typeof state.reply.id!=="string"||state.reply.sessionID!==state.selected)))
          throw Error("Saved Remote draft state is invalid");
        tabDrafts.clear();for(const [id,text] of state.drafts)tabDrafts.set(id,text);
        if(typeof renderMentionChips==="function")setTimeout(renderMentionChips,0);
        if(Array.isArray(state.mentions)&&typeof tabMentionLists!=="undefined"){tabMentionLists.clear();for(const entry of state.mentions)if(Array.isArray(entry)&&typeof entry[0]==="string"&&Array.isArray(entry[1])){const list=entry[1].filter(item=>typeof item?.id==="string"&&typeof item?.label==="string").map(item=>({id:item.id,label:item.label}));if(list.length)tabMentionLists.set(entry[0],list)}}
        selected=state.selected;$("draft").value=tabDrafts.get(selected)||"";$("mode").value=state.mode;
        chatInputReply=state.reply?{...state.reply,token}:null;$("actionError").textContent=state.error;
        sessionStorage.removeItem(uiReloadStorageKey);
        if(state.revision!==uiRevision){blockedUIRevision=state.revision;
          $("uiUpdateStatus").textContent="The host returned an older Remote interface. Automatic refresh paused to avoid a reload loop; your drafts were restored."}
        return state.focus?{start:state.selectionStart,end:state.selectionEnd}:null;
      }catch(error){uiRestoreFailed=true;$("uiUpdateStatus").textContent=`Could not restore Remote drafts: ${error.message}. Automatic refresh paused; the saved state was retained.`}
    }
    function clearUIReloadState(){pendingUIRevision=null;blockedUIRevision=null;uiMutationWarning="";uiRestoreFailed=false;scheduleUIReload();
      try{sessionStorage.removeItem(uiReloadStorageKey)}catch(error){$("uiUpdateStatus").textContent=`Could not clear saved Remote drafts: ${error.message}`}}
    for(const name of ["input","change","pointerdown","keydown","wheel","touchmove"])document.addEventListener(name,()=>{uiLastInteraction=Date.now()},{passive:true});
    document.addEventListener("compositionstart",()=>{uiComposing=true});
    document.addEventListener("compositionend",()=>{uiComposing=false;uiLastInteraction=Date.now()});
    // The native Mac embed exposes this bridge; ordinary browsers keep the top tab strip.
    // Native shells (Mac Remote, Cantrip Gateway for Windows) get the left tab list and an unpair hook.
    const sidebarLayout=Boolean(window.webkit?.messageHandlers?.cantripRemoteUnpair||window.cantripGateway?.sidebarLayout);
    var mascotThinkingReady=false;
    if(sidebarLayout){document.documentElement.classList.add("remote-sidebar");$("sessionSidebar").classList.remove("hidden");$("sessionSidebar").append($("sessions"));$("sessionSidebarHeader").append($("newSection"),$("newSession"));$("sessionProgress").prepend(thinkingMascotIndicator(),hourglassIndicator())}
    function connection(active){document.documentElement.dataset.cantripConnected=active?"true":"false";const label=document.querySelector(".connection-label");if(label)label.textContent=active?(cluster.device()?`Connected through ${cluster.device()}`:"Connected"):"Reconnecting…";updateProgressConnection();renderPersonalMascot()}
    function thinkingMascotIndicator(isLocalPrivate=false){const canvas=document.createElement("canvas");canvas.className="mascot-thinking-indicator";canvas.setAttribute("aria-hidden","true");canvas.dataset.localPrivate=String(Boolean(isLocalPrivate));if(mascotThinkingReady)paintThinkingMascot(canvas);return canvas}
    function syncThinkingMascot(container,isLocalPrivate){const canvas=container?.querySelector(".mascot-thinking-indicator");if(!canvas)return;const next=String(Boolean(isLocalPrivate));if(canvas.dataset.localPrivate!==next){canvas.dataset.localPrivate=next;if(mascotThinkingReady)paintThinkingMascot(canvas)}}
    function setText(node,text){if(node.textContent!==text)node.textContent=text}
    function progressSummary(session){const parts=[session.pendingInputCount?"Needs your input":session.isStreaming?(session.status||"Working…"):isSessionChecking(session)?checksText(session):isSessionWaiting(session)?waitSummaryText(session):(session.canResume?"Paused":"Ready")];const device=session.device;if(device?.state==="moving")return `Moving to ${device.to||"another device"}…`;if(device?.state==="failed")parts.unshift(`Couldn’t move to ${device.to||"the other device"}`);else if(device?.name)parts.unshift(device.online===false?`${device.name} is offline`:`On ${device.name}`);if(session.isLocalPrivate)parts.unshift("Self-hosted, saved");if(session.queuedCount>0)parts.push(`${session.queuedCount} queued`);return parts.join(" · ")}
    function updateProgressConnection(){if(!sidebarLayout)return;const connected=document.documentElement.dataset.cantripConnected==="true";
      for(const button of $("sessions").querySelectorAll(".session-select")){const summary=connected?button.dataset.status:`Last known: ${button.dataset.status}`;setText(button.querySelector(".session-status"),summary);button.title=`${button.dataset.title} — ${summary}${button.dataset.locked==="true"?" · Locked":""}`;button.setAttribute("aria-label",button.title)}
      const progress=$("sessionProgress");if(!progress.classList.contains("hidden")){const summary=connected?progress.dataset.status:`Reconnecting… Last known: ${progress.dataset.status}`;setText($("sessionProgressText"),summary);progress.title=summary}}
    function renderEnvironment(session){const line=$("sessionEnvironment"),env=session?.environment;line.classList.toggle("hidden",!env);if(!env){line.textContent="";line.title="";return}
      const text=`${env.name} · ${env.label}`;if(line.textContent!==text)line.textContent=text;line.classList.toggle("warn",Boolean(env.problems?.length));
      line.title=[env.developerDir?`DEVELOPER_DIR=${env.developerDir}`:"",env.path?.length?`PATH first: ${env.path.join(":")}`:"",env.variables?.length?`Variables: ${env.variables.join(" ")}`:"",...(env.problems||[])].filter(Boolean).join("\\n")}
    function renderProgress(session){renderEnvironment(session);renderWaitingBanner(session);if(!sidebarLayout)return;const progress=$("sessionProgress");progress.classList.toggle("hidden",!session);progress.dataset.streaming=String(Boolean(session?.isStreaming));progress.dataset.waiting=String(isSessionWaiting(session));progress.dataset.status=session?progressSummary(session):"";syncThinkingMascot(progress,session?.isLocalPrivate);if(!session)setText($("sessionProgressText"),"");updateProgressConnection()}
    function atBottom(){const root=document.scrollingElement||document.documentElement;return root.scrollHeight-root.clientHeight-root.scrollTop<=4}
    // historyScrollIntent: the latest input gesture points upward (cleared by each render).
    // historyReading: the reader is heading into older history, so loaded pages may chain.
    // restoredScrollTop: where Remote itself last positioned the page, so that scroll is not mistaken for reading.
    let historyScrollIntent=false,historyReading=false,lastHistoryScrollTop=0,lastHistoryScrollHeight=0,restoredScrollTop=null,historyTouchY=null,touchScrolling=false;
    let historyAnchorRows=()=>Array.from($("messages").querySelectorAll("article[data-message-id]"));
    let renderScrollRevision=0;
    function positionConversation(top){const root=document.scrollingElement||document.documentElement;root.scrollTop=top;restoredScrollTop=root.scrollTop}
    function visibleHistoryAnchor(){for(const row of historyAnchorRows()){const bounds=row.getBoundingClientRect();if(bounds.bottom>0&&bounds.top<innerHeight)return {id:row.dataset.messageId,top:bounds.top}}return null}
    function settleConversationPosition(anchor,target,shouldFollow,revision){return new Promise(resolve=>{const root=document.scrollingElement||document.documentElement;let attempts=0,stable=0;
      const step=()=>requestAnimationFrame(()=>{if(revision!==renderScrollRevision){resolve();return}
        const row=anchor&&historyAnchorRows().find(item=>item.dataset.messageId===anchor.id);
        if(row){const delta=row.getBoundingClientRect().top-anchor.top;if(Math.abs(delta)>=0.5){positionConversation(root.scrollTop+delta);stable=0}else stable++}
        else{if(!attempts&&followOutput&&!touchScrolling)positionConversation(target);stable=2}
        attempts++;if(!anchor||attempts>=6||stable>=2){followOutput=shouldFollow&&followOutput;suppressScroll=false;resolve()}else step()});
      step()})}
    function nearHistoryTop(){return (document.scrollingElement||document.documentElement).scrollTop<=Math.max(600,innerHeight)}
    function requestHistoryOnScroll(){if(historyScrollIntent&&!suppressScroll&&!document.querySelector("dialog[open]")&&nearHistoryTop())loadOlderMessages(true)}
    function historyGesture(upward){historyScrollIntent=upward;historyReading=upward;if(upward){followOutput=false;requestHistoryOnScroll()}}
    addEventListener("wheel",event=>{if(event.target.closest("#sessions")||!event.deltaY)return;historyGesture(event.deltaY<0)},{passive:true});
    addEventListener("touchstart",event=>{touchScrolling=!event.target.closest("#sessions");historyTouchY=event.touches[0]?.clientY??null;historyScrollIntent=false},{passive:true});
    addEventListener("touchmove",event=>{const y=event.touches[0]?.clientY;if(y!==undefined&&historyTouchY!==null&&y!==historyTouchY&&!event.target.closest("#sessions"))historyGesture(y>historyTouchY);historyTouchY=y??null},{passive:true});
    addEventListener("touchend",()=>{touchScrolling=false},{passive:true});addEventListener("touchcancel",()=>{touchScrolling=false},{passive:true});
    addEventListener("keydown",event=>{if(event.target.closest("input,textarea,select,[contenteditable],#sessions")||document.querySelector("dialog[open]"))return;
      const upward=["ArrowUp","PageUp","Home"].includes(event.key)||(event.key===" "&&event.shiftKey);if(upward||["ArrowDown","PageDown","End"," "].includes(event.key))historyGesture(upward)});
    // Any upward scroll Remote did not cause (momentum after a render, scrollbar drags, find, assistive tech)
    // is reading; content shrinking above the reader is layout, not intent.
    addEventListener("scroll",()=>{const root=document.scrollingElement||document.documentElement,top=root.scrollTop,height=root.scrollHeight,restored=restoredScrollTop!==null&&Math.abs(top-restoredScrollTop)<1;restoredScrollTop=null;
      if(!suppressScroll&&!restored){followOutput=atBottom();if(followOutput)historyReading=false;if(top<lastHistoryScrollTop&&height>=lastHistoryScrollHeight){historyScrollIntent=true;historyReading=true;requestHistoryOnScroll()}}
      lastHistoryScrollTop=top;lastHistoryScrollHeight=height},{passive:true});
    // GET answers the Mac tagged (a weak ETag of the body), by URL: the next read sends the tag as If-None-Match
    // and a 304 (no body) reuses the kept text, so polling an unchanged tab list costs a few hundred bytes.
    const revalidatedReads=new Map(),revalidatedLimit=16,revalidatedMaxChars=4194304;
    function keepRead(path,response,text,keptTag){const etag=response.headers?.get?.("ETag")||keptTag;revalidatedReads.delete(path);
      if(!etag||!(response.ok||keptTag)||!text||text.length>revalidatedMaxChars)return;revalidatedReads.set(path,{etag,text});
      while(revalidatedReads.size>revalidatedLimit)revalidatedReads.delete(revalidatedReads.keys().next().value)}
    \(RemoteControlServer.webAppClusterScript);async function api(path,options={}){options.headers={...(options.headers||{}),Authorization:`Bearer ${token}`};if(options.body)options.headers["Content-Type"]="application/json";
      if(uiNavigating)throw Error("Remote is updating; this request was not sent.");
      path+=(path.includes("?")?"&":"?")+"history=recent&steps=summary&reasoning=summary";
      const controller=(!options.method||options.method==="GET")?new AbortController():null;
      const segments=path.split("?")[0].split("/").filter(Boolean),historyRead=segments.slice(0,3).join("/")==="api/v1/sessions"&&(segments.length===4||(segments.length===6&&segments[4]==="messages"));
      if(sidebarLayout&&controller&&historyRead&&segments.length===4&&!new URLSearchParams(path.split("?")[1]).has("before"))path+="&recentExchanges=3";
      const kept=controller?revalidatedReads.get(path):null;if(kept)options.headers["If-None-Match"]=kept.etag;
      const externalSignal=options.signal,abort=()=>controller?.abort();
      if(externalSignal?.aborted)abort();else externalSignal?.addEventListener("abort",abort,{once:true});
      const deadline=controller?setTimeout(()=>controller.abort(),historyRead||options.wait?20000:8000):null;if(controller)options.signal=controller.signal;
      if(!controller)uiActiveWrites++;
      try{const response=await cluster.request(path,options),notModified=response.status===304&&Boolean(kept),text=notModified?kept.text:await response.text();
        if(controller)keepRead(path,response,text,notModified?kept.etag:null);const data=JSON.parse(text);if(!response.ok&&!notModified){const error=new Error(data.error||`HTTP ${response.status}`);error.status=response.status;error.data=data;throw error}return data}
      catch(error){if(!controller)uiMutationWarning=`A Remote action failed: ${error.message}. Check the conversation before retrying; it was not resent.`;throw error}
      finally{externalSignal?.removeEventListener("abort",abort);if(deadline!==null)clearTimeout(deadline);if(!controller){uiActiveWrites--;scheduleUIReload()}}}
    function pair(show){$("pair").classList.toggle("hidden",!show);$("app").classList.toggle("hidden",show);if(show){revalidatedReads.clear();resetPersonalMascot();connection(false);if(timer){clearInterval(timer);timer=null}}}
    let refreshTask=null,refreshRequested=false,sessionItems=[],agentSessionMap=new Map(),draggedTabID=null,draggedSectionID=null,movingTab=false,tabOrderRevision=0,loadingHistory=false;
    // Sections come from the Mac; which ones are collapsed is this browser's choice.
    const collapsedSectionsKey="cantrip.collapsedSections",looseSectionID="tabs";let tabSections=[],sectionsSupported=false,clusterDevices=[],collapsedSections=new Set(),expandedIdleGroups=new Set();
    try{collapsedSections=new Set(JSON.parse(localStorage.getItem(collapsedSectionsKey)||"[]"))}catch{}
    const tabDrafts=new Map(),tabMentionLists=new Map(),tabReplyTargets=new Map(),childConversations=new Map();
    function selectTab(id){if(selected)tabDrafts.set(selected,$("draft").value);selected=id;$("draft").value=tabDrafts.get(id)||"";renderPersonalMascot();if(typeof renderReplyBanner==="function")renderReplyBanner();if(typeof syncSlashCommands==="function")syncSlashCommands();if(typeof renderMentionChips==="function"){renderMentionChips();syncMentions()}if(typeof suggestConnector==="function")suggestConnector()}
    // historyPaused: tabs whose last older page failed; automatic loading waits for Retry.
    const historyCache=new Map(),expandedHistory=new Set(),historyPaused=new Map(),forceFullResync=new Set(),unreconciledSSEMessages=new Map(),initialHistoryGroups=sidebarLayout?3:11,maximumShownMessages=150;
    function isHiddenProtocolFenceInfo(info){const parts=String(info||"").trim().split(/[ \t{]+/).filter(Boolean);let tag=(parts[0]||"").toLowerCase().replace(/^[:`~ ]+|[:`~ ]+$/g,"").replace(/_/g,"-");if(tag==="json")tag=(parts[1]||"").toLowerCase().replace(/^[:`~ ]+|[:`~ ]+$/g,"").replace(/_/g,"-");return Boolean(tag)&&(tag==="cantrip"||tag.startsWith("cantrip-")||["card","places","weather","watch","watch-surface","overlay","shared-context"].includes(tag))}
    function isPendingProtocolFenceInfo(info){const norm=String(info||"").trim().toLowerCase().replace(/_/g,"-");if(!norm||"json".startsWith(norm))return true;const tag=(norm.startsWith("json ")||norm.startsWith("json\\t"))?norm.slice(4).trim():norm;return !tag||["cantrip","places","weather","card","watch","overlay","shared-context"].some(p=>p.startsWith(tag)||tag.startsWith(p))}
    function containsHiddenProtocolFence(text){const s=String(text||"");if(!s.includes("```")&&!s.includes("~~~"))return false;let inNormal=null;for(const line of s.split("\\n")){const t=line.trim();if(inNormal){if(t.length>=inNormal.count&&[...t].every(c=>c===inNormal.mark))inNormal=null;continue}const ch=t[0];if(ch==="`"||ch==="~"){let n=0;while(n<t.length&&t[n]===ch)n++;const info=t.slice(n).trim();if(n>=3&&!(ch==="`"&&info.includes("`"))){if(isHiddenProtocolFenceInfo(info))return true;inNormal={mark:ch,count:n}}}}return false}
    function stripHiddenProtocolFences(text,streaming=false){const s=String(text||"");if(!s.includes("```")&&!s.includes("~~~"))return s;const lines=s.split("\\n"),kept=[];let open=null,modified=false;for(let i=0;i<lines.length;i++){const line=lines[i],t=line.trim();if(open){const closes=t.length>=open.count&&[...t].every(c=>c===open.mark);if(!open.hidden)kept.push(line);if(closes)open=null;continue}const ch=t[0];if(ch==="`"||ch==="~"){let n=0;while(n<t.length&&t[n]===ch)n++;const info=t.slice(n).trim();if(n>=3&&!(ch==="`"&&info.includes("`"))){if(isHiddenProtocolFenceInfo(info)){open={mark:ch,count:n,hidden:true};modified=true;continue}if(streaming&&i===lines.length-1&&isPendingProtocolFenceInfo(info)){modified=true;continue}open={mark:ch,count:n,hidden:false};kept.push(line);continue}}kept.push(line)}return modified?kept.join("\\n").trim():s}
    function markUnreconciledSSE(sessionID,messageID){if(!sessionID||!messageID)return;let set=unreconciledSSEMessages.get(sessionID);if(!set){set=new Set();unreconciledSSEMessages.set(sessionID,set)}set.add(messageID)}
    function messageHasFinalizedEnrichment(m,old){return ((m.cards?.length||0)>0&&JSON.stringify(m.cards)!==JSON.stringify(old.cards||[]))||((m.delegations?.length||0)>0&&JSON.stringify(m.delegations)!==JSON.stringify(old.delegations||[]))||(Boolean(m.weatherCard)&&JSON.stringify(m.weatherCard)!==JSON.stringify(old.weatherCard||null))||(Boolean(m.placeCard)&&JSON.stringify(m.placeCard)!==JSON.stringify(old.placeCard||null))||((m.linkPreviews?.length||0)>0&&JSON.stringify(m.linkPreviews)!==JSON.stringify(old.linkPreviews||[]))||((m.inlineCanvases?.length||0)>0&&JSON.stringify(m.inlineCanvases)!==JSON.stringify(old.inlineCanvases||[]))||(Boolean(m.checkpoint)&&JSON.stringify(m.checkpoint)!==JSON.stringify(old.checkpoint||null))||(containsHiddenProtocolFence(old.text)&&!containsHiddenProtocolFence(m.text))}
    function historySuffix(messages,groups){if(groups<=0)return [];const prompts=messages.flatMap((m,i)=>m.role==="user"?[i]:[]);return prompts.length>groups?messages.slice(prompts[prompts.length-groups]):messages}
    function canAutomaticallyLoadHistory(session){return Boolean(session?.hasOlderMessages&&!historyPaused.has(session.id))}
    // The row keeps its height for paged tabs, so progress or reaching the start never moves the text being read.
    // A retry shows progress in place of the error, so a repeated failure is announced again.
    function updateHistoryControls(session){const older=Boolean(session?.hasOlderMessages),failure=older?historyPaused.get(session.id):null,loading=older&&loadingHistory,row=$("olderHistory");
      row.classList.toggle("hidden",!session?.supportsPagedHistory);row.dataset.state=loading?"loading":failure?"failed":"idle";row.classList.toggle("has-retry",Boolean(failure));
      setText($("olderHistoryText"),loading?"Loading older messages…":failure||"");
      $("olderMessages").classList.toggle("hidden",!failure);$("olderMessages").disabled=loadingHistory;
      // Stays mounted while loading so a screen reader's focus is not dropped.
      $("olderHistoryReader").classList.toggle("hidden",!older||Boolean(failure));$("olderHistoryReader").setAttribute("aria-disabled",String(loading))}
    function continueHistoryReading(id){setTimeout(()=>{if(historyReading&&selected===id&&!document.querySelector("dialog[open]")&&nearHistoryTop())loadOlderMessages(true)},120)}
    function cacheSession(session,merge=true){const previous=historyCache.get(session.id);
      const wasDelta=session.isDelta===true,incomingAnchorID=session.deltaAnchorID||null;
      const incomingMessageIDs=new Set((session.messages||[]).map(m=>m.id));
      const pendingSSE=typeof unreconciledSSEMessages!=="undefined"?unreconciledSSEMessages.get(session.id):null;
      session={...session};delete session.isDelta;delete session.deltaAnchorID;delete session.afterSeq;
      if(merge&&previous&&Array.isArray(previous.messages)&&previous.messages.length&&previous.historyStartID===session.historyStartID&&JSON.stringify(previous.deletedMessageIDs||[])===JSON.stringify(session.deletedMessageIDs||[])&&typeof previous.latestSeq==="number"&&typeof session.latestSeq==="number"&&previous.latestSeq>0&&session.latestSeq>0&&session.latestSeq<previous.latestSeq){
        const prevByID=new Map(previous.messages.map(m=>[m.id,m]));
        const hasNewer=(session.messages||[]).some(m=>{const old=prevByID.get(m.id);if(!old)return true;if((m.text||"").length>(old.text||"").length||(m.activities||[]).length>(old.activities||[]).length)return true;if(typeof messageHasFinalizedEnrichment==="function"&&messageHasFinalizedEnrichment(m,old))return true;if(pendingSSE?.has(m.id)&&(m.text||"")!==(old.text||""))return true;return false});
        if(!hasNewer)return previous}
      const startChanged=Boolean(previous&&previous.historyStartID!==session.historyStartID);
      if(startChanged)historyPaused.delete(session.id);
      let stitched=false;
      if(merge&&previous&&session.historyStartID&&Array.isArray(previous.messages)&&previous.messages.length){
        let prior=previous.messages,priorOlder=previous.hasOlderMessages,canMerge=!startChanged;
        if(startChanged&&session.historyStartID!=="empty"){
          const trimIdx=prior.findIndex(m=>m.id===session.historyStartID);
          if(trimIdx>=0){prior=prior.slice(trimIdx);priorOlder=false;canMerge=true}
          else if(session.previousMessageID&&prior.some(m=>m.id===session.previousMessageID)){canMerge=true}
          else if(incomingAnchorID&&prior.some(m=>m.id===incomingAnchorID)){canMerge=true}}
        if(canMerge){
          const msgs=session.messages||[];
          const overlap=msgs[0]?.id?prior.findIndex(m=>m.id===msgs[0].id):-1;
          const replaceAnchor=(overlap<0&&msgs.length>0&&incomingAnchorID)?prior.findIndex(m=>m.id===incomingAnchorID):-1;
          const prevAnchor=(overlap<0&&replaceAnchor<0&&session.previousMessageID)?prior.findLastIndex(m=>m.id===session.previousMessageID):-1;
          const emptyAnchor=(overlap<0&&replaceAnchor<0&&prevAnchor<0&&msgs.length===0&&incomingAnchorID)?prior.findLastIndex(m=>m.id===incomingAnchorID):-1;
          const cut=overlap>=0?overlap:(replaceAnchor>=0?replaceAnchor:(prevAnchor>=0?prevAnchor+1:(emptyAnchor>=0?emptyAnchor+1:-1)));
          if(cut>=0){const incoming=new Set(msgs.map(m=>m.id));
            session={...session,messages:[...prior.slice(0,cut).filter(m=>!incoming.has(m.id)),...msgs],hasOlderMessages:priorOlder};stitched=true}}}
      if(wasDelta&&!stitched){
        if(previous&&Array.isArray(previous.messages)&&previous.messages.length){
          session={...session,messages:previous.messages,hasOlderMessages:previous.hasOlderMessages,latestSeq:previous.latestSeq}}
        session.historyRevision=null;if(typeof forceFullResync!=="undefined")forceFullResync.add(session.id)}
      else{if(typeof forceFullResync!=="undefined")forceFullResync.delete(session.id);if(pendingSSE?.size){const liveTailID=session.isStreaming?(session.messages||[]).findLast(m=>m.role==="assistant")?.id:null;for(const id of incomingMessageIDs)if(id!==liveTailID)pendingSSE.delete(id);const currentIDs=new Set((session.messages||[]).map(m=>m.id));for(const id of [...pendingSSE])if(!currentIDs.has(id))pendingSSE.delete(id);if(!pendingSSE.size)unreconciledSSEMessages.delete(session.id)}}
      // A poll that started before the latest progress frame may still carry new text or cards.
      if(merge&&!startChanged&&previous?.isStreaming&&session.isStreaming&&session.latestSeq<previous.liveProgressSeq&&
          JSON.stringify(previous.deletedMessageIDs||[])===JSON.stringify(session.deletedMessageIDs||[])){
        const live=previous.messages.findLast(isAssistantReply),idx=session.messages.findLastIndex(m=>m.id===live?.id);
        if(idx>=0&&session.messages[idx].completedAt==null){
          const {activities,activityTimeline,reasoning,reasoningBytes}=live;
          session.messages=[...session.messages];session.messages[idx]={...session.messages[idx],activities,activityTimeline,reasoning,reasoningBytes};
          session.liveProgressSeq=previous.liveProgressSeq;session.status=previous.status}}
      if(startChanged&&!stitched)expandedHistory.delete(session.id);
      // Messages deleted on any device leave older pages loaded earlier too.
      if(session.deletedMessageIDs?.length){const gone=new Set(session.deletedMessageIDs);session={...session,messages:session.messages.filter(m=>!gone.has(m.id))}}
      const maxShown=typeof maximumShownMessages==="number"?maximumShownMessages:150;
      const isOpenTab=typeof selected!=="undefined"&&session.id===selected;
      const keepsShownMessages=stitched&&isOpenTab&&session.messages.length<=maxShown;
      if(stitched&&isOpenTab&&!expandedHistory.has(session.id)&&session.supportsPagedHistory&&session.messages.length>maxShown){
        let start=session.messages.length-maxShown;
        if(session.messages[start].role!=="user"){const prompt=session.messages.slice(0,start).findLastIndex(m=>m.role==="user");if(prompt>=0)start=prompt}
        if(start>0)session={...session,messages:session.messages.slice(start),hasOlderMessages:true}}
      else if(!expandedHistory.has(session.id)&&!keepsShownMessages&&session.supportsPagedHistory){const bounded=historySuffix(session.messages,initialHistoryGroups);
        if(bounded.length<session.messages.length)session={...session,messages:bounded,hasOlderMessages:true}}
      if(!expandedHistory.has(session.id)&&!keepsShownMessages&&session.supportsPagedHistory&&session.messages.length>120&&(!sidebarLayout||!session.messages.some(m=>m.role==="user"))){
        let start=session.messages.length-120;
        if(session.messages[start].role!=="user"){const prompt=session.messages.slice(0,start).findLastIndex(m=>m.role==="user");if(prompt>=0)start=prompt}
        if(start>0)session={...session,messages:session.messages.slice(start),hasOlderMessages:true}}
      // Older pages cached here are never fetched again: a background agent the Mac no longer runs (not in
      // backgroundTaskIDs) shows as finished instead of running with a Stop the Mac answers "already finished".
      if(Array.isArray(session.backgroundTaskIDs)){const running=new Set(session.backgroundTaskIDs),stale=a=>a.background&&(a.status==="queued"||a.status==="running"||a.status==="idle")&&!running.has(a.id);
        if(session.messages.some(m=>m.subagents?.some(stale)))session={...session,messages:session.messages.map(m=>m.subagents?.some(stale)?{...m,subagents:m.subagents.map(a=>stale(a)?{...a,status:"completed",canCancel:false}:a)}:m)}}
      historyCache.delete(session.id);historyCache.set(session.id,session);while(historyCache.size>5){const id=historyCache.keys().next().value;historyCache.delete(id);expandedHistory.delete(id);historyPaused.delete(id);if(typeof sseLastIDs!=="undefined")sseLastIDs.delete(id);if(typeof forceFullResync!=="undefined")forceFullResync.delete(id);if(typeof unreconciledSSEMessages!=="undefined")unreconciledSSEMessages.delete(id)}return session}
    function scheduleRefresh(){if(timer)clearTimeout(timer);timer=null;if(!token||document.hidden||uiNavigating)return;
      // Relax polling to a 45s safety heartbeat while SSE is healthy (multiplexing sidebar + Home revisions) (20s in a cluster);
      // immediately fall back to 1.5s busy / 5s idle polling whenever SSE disconnects.
      const selectedAgent=agentSessionMap.get(selected),busy=sessionItems.some(s=>s.id===selected&&(s.isStreaming||s.queuedCount))||(selectedAgent&&(selectedAgent.isStreaming||selectedAgent.queuedCount))||$("historyError").textContent||document.documentElement.dataset.cantripConnected!=="true";
      const sseLive=sseConnectedID&&sseConnectedID===selected&&!$("historyError").textContent&&document.documentElement.dataset.cantripConnected==="true";
      timer=setTimeout(refresh,sseLive?(cluster.saved?.main?20000:45000):(busy?1500:5000))}
    let sseAbort=null,sseTargetKey=null,sseConnectedID=null,sseUnsupported=false,sseRetryTimer=null,webHomeRevisions=null;const sseLastIDs=new Map();
    function stopWebSSE(resetUnsupported=false){finishWebReply();if(sseRetryTimer){clearTimeout(sseRetryTimer);sseRetryTimer=null}if(sseAbort){sseAbort.abort();sseAbort=null}sseTargetKey=null;sseConnectedID=null;if(resetUnsupported){sseUnsupported=false;sseLastIDs.clear();webHomeRevisions=null}}
    function applyWebSSEEvent(sessionID,eventName,payload){if(!payload||sessionID!==selected)return;
      if(eventName==="sessionsStatus"){const incoming=Array.isArray(payload.sessions)?payload.sessions:[];
        const byID=new Map();if(payload.home?.id)byID.set(payload.home.id,payload.home);for(const item of incoming)if(item?.id)byID.set(item.id,item);
        const existingIDs=new Set(sessionItems.filter(s=>!s.isLocalPrivate).map(s=>s.id));const incomingIDs=new Set(byID.keys());
        let membershipChanged=existingIDs.size!==incomingIDs.size;if(!membershipChanged)for(const id of incomingIDs)if(!existingIDs.has(id)){membershipChanged=true;break}
        if(membershipChanged){refresh();return}
        let changed=false;const nextSessions=sessionItems.map(s=>{const u=byID.get(s.id);if(!u)return s;
          const nextStreaming=Boolean(u.isStreaming),nextQueued=Number(u.queuedCount)||0,nextPending=Number(u.pendingInputCount)||0,nextWaiting=Boolean(u.isWaiting),nextWaits=Number(u.activeWaitCount)||0,nextChecks=u.checksRunning===true,nextChecksDetail=nextChecks?(u.checksDetail||null):null,nextRev=u.historyRevision??s.historyRevision,nextStatus=u.status!==undefined?u.status:s.status;
          if(s.isStreaming===nextStreaming&&s.queuedCount===nextQueued&&(s.pendingInputCount||0)===nextPending&&Boolean(s.isWaiting)===nextWaiting&&(s.activeWaitCount||0)===nextWaits&&Boolean(s.checksRunning)===nextChecks&&(s.checksDetail||null)===nextChecksDetail&&s.historyRevision===nextRev&&s.status===nextStatus)return s;
          changed=true;return {...s,isStreaming:nextStreaming,queuedCount:nextQueued,pendingInputCount:nextPending,isWaiting:nextWaiting,activeWaitCount:nextWaits,checksRunning:nextChecks||undefined,checksDetail:nextChecksDetail||undefined,historyRevision:nextRev,status:nextStatus}});
        // A prompt opening/closing on the open tab arrives only as its pendingInputCount: fetch the tab now, not at the 45 s heartbeat.
        if(changed)renderSessions(nextSessions);const openTab=byID.get(selected),openCached=historyCache.get(selected);if(openTab&&openCached&&(Number(openTab.pendingInputCount)||0)!==(openCached.pendingInputs||[]).length)refresh();return}
      if(eventName==="homeRevisions"){webHomeRevisions=payload;if(payload.approvalsRevision&&typeof noteApprovals==="function")noteApprovals(payload.approvalsRevision);
        if(tasksState&&((payload.tasksRevision&&payload.tasksRevision!==tasksState.revision)||(payload.viewsRevision&&payload.viewsRevision!==tasksState.viewsRevision)||(payload.goalsRevision&&payload.goalsRevision!==tasksState.goalsRevision)||(payload.decisionsRevision&&payload.decisionsRevision!==tasksState.decisionsRevision)||(payload.leasesRevision&&payload.leasesRevision!==tasksState.leasesRevision)||(payload.liveCardsRevision&&payload.liveCardsRevision!==tasksState.liveCards?.revision))){loadTasks()}
        return}
      if(payload.sessionID!==sessionID)return;if(eventName==="resync")return beginWebResync(sessionID,payload.streamingMessageID);
      if(eventName==="textDelta"&&holdForWebResync(sessionID,payload))return;const cached=historyCache.get(sessionID);if(!cached)return;
      if(eventName==="textDelta"){const msgs=[...(cached.messages||[])];let idx=msgs.findLastIndex(m=>m.id===payload.messageID);const delta=String(payload.delta||""),offset=Number(payload.offset)||0;
        const previous=msgs[idx];
        if(idx>=0){const next=mergeWebText(previous,delta,offset);if(next===null){markUnreconciledSSE(sessionID,payload.messageID);refresh();return}if(next===previous)return;msgs[idx]=next}
        else if(offset===0){idx=msgs.length;msgs.push({id:payload.messageID,role:"assistant",text:delta,thinking:"",activities:[]})}else{markUnreconciledSSE(sessionID,payload.messageID);refresh();return}
        markUnreconciledSSE(sessionID,payload.messageID);
        const next={...cached,messages:msgs,isStreaming:true};historyCache.set(sessionID,next);if(selected===sessionID)queueWebReply(next,msgs[idx],previous);return}
      if(eventName==="thinkingSummary"||eventName==="stepDelta")return applyWebProgress(cached,eventName,payload);
      if(eventName==="status")return applyWebStatus(cached,payload);
      if(eventName==="turnComplete"||eventName==="messageUpdated"){if(payload.messageID)markUnreconciledSSE(sessionID,payload.messageID);const next={...cached,isStreaming:Boolean(payload.isStreaming),queuedCount:Number(payload.queuedCount)||0,status:eventName==="turnComplete"&&!payload.isStreaming?null:cached.status};historyCache.set(sessionID,next);if(selected===sessionID)render(next);refresh()}}
    function syncWebSSE(sessionID,summary){if(!token||document.hidden||uiNavigating||sseUnsupported||!sessionID||summary?.supportsSSE!==true){stopWebSSE();return}
      const key=`${token}:${sessionID}`;if(sseTargetKey===key&&sseAbort)return;stopWebSSE();sseTargetKey=key;
      const ctrl=new AbortController();sseAbort=ctrl;const headers={Authorization:`Bearer ${token}`,Accept:"text/event-stream"};
      const lastID=Math.max(Number(sseLastIDs.get(sessionID))||0,summary?.latestSeq||0);if(lastID)headers["Last-Event-ID"]=String(lastID);
      (async()=>{try{const res=await cluster.request(`/api/v1/sessions/${encodeURIComponent(sessionID)}/events`,{headers,signal:ctrl.signal,cache:"no-store"});
        if(sseAbort!==ctrl||sessionID!==selected)return;
        if(res.status===404||res.status===405){sseUnsupported=true;stopWebSSE();return}
        if(!res.ok||!res.body)throw new Error(`HTTP ${res.status}`);
        sseConnectedID=sessionID;scheduleRefresh();const reader=res.body.getReader(),dec=new TextDecoder();let buf="",ev="message",evID=null,data=[];
        while(!ctrl.signal.aborted){const {done,value}=await reader.read();if(done||sseAbort!==ctrl||sessionID!==selected)break;buf+=dec.decode(value,{stream:true});
          let nl;while((nl=buf.indexOf("\\n"))>=0){const line=buf.slice(0,nl).replace(/\\r$/,"");buf=buf.slice(nl+1);
            if(!line){if(data.length){const payload=JSON.parse(data.join("\\n"));
              applyWebSSEEvent(sessionID,ev,payload);
              if(payload.sessionID===sessionID&&Number(evID)>Number(sseLastIDs.get(sessionID)||0))sseLastIDs.set(sessionID,evID)}
              ev="message";evID=null;data=[];continue}
            if(line.startsWith(":"))continue;const c=line.indexOf(":");const f=c>=0?line.slice(0,c):line;let v=c>=0?line.slice(c+1):"";if(v.startsWith(" "))v=v.slice(1);
            if(f==="event")ev=v;else if(f==="id")evID=v;else if(f==="data")data.push(v)}}}catch{}
        if(sseAbort===ctrl){finishWebReply();sseAbort=null;sseConnectedID=null;scheduleRefresh();if(token&&!document.hidden&&!sseUnsupported&&selected===sessionID){sseRetryTimer=setTimeout(()=>{sseTargetKey=null;syncWebSSE(sessionID,summary)},3000)}}})()}
    function refresh(){refreshRequested=true;if(refreshTask)return refreshTask;
      refreshTask=(async()=>{while(refreshRequested&&token){refreshRequested=false;const requestedID=selected,requestToken=token,orderRevision=tabOrderRevision,mascotEpoch=personalConnectionEpoch;
        let listedSuccessfully=false,requestSelection=requestedID;
        try{const listed=await api("/api/v1/sessions");if(token!==requestToken||orderRevision!==tabOrderRevision||mascotEpoch!==personalConnectionEpoch)continue;connection(true);listedSuccessfully=true;observePersonalMascot(listed);clusterListed(listed);observeUIRevision(cluster.device()?uiRevision:listed.uiRevision);if(typeof noteMacSettings==="function")noteMacSettings(listed);if(typeof noteApprovals==="function")noteApprovals(listed.approvalsRevision);tabSections=listed.sections||[];sectionsSupported=listed.supportsTabSections===true;clusterDevices=listed.devices||[];$("newSection").classList.toggle("hidden",!sectionsSupported);renderHomeInputs(listed.homeInputs||[]);
          agentSessionMap=new Map(Object.values(listed.agentSessions||{}).map(s=>[s.id,s]));
          // Cantrip Home is pinned first when the Mac has it on; it is never closed or moved.
          const sessions=listed.home?[listed.home,...listed.sessions]:listed.sessions;$("homeTasks").classList.toggle("hidden",!listed.home);$("homeArtifacts").classList.toggle("hidden",!listed.home);$("homeBackground").classList.toggle("hidden",!listed.home);
          for(const id of historyCache.keys())if(!sessions.some(s=>s.id===id)&&!agentSessionMap.has(id)){historyCache.delete(id);expandedHistory.delete(id);historyPaused.delete(id);forceFullResync.delete(id);unreconciledSSEMessages.delete(id)}
          if(selected!==requestedID){refreshRequested=true;continue}
          if(tabLink&&(sessions.some(s=>s.id===tabLink)||agentSessionMap.has(tabLink))){selectTab(tabLink);tabLink=null;history.replaceState(null,"",location.pathname+location.search)}
          if(!selected||(!sessions.some(s=>s.id===selected)&&!agentSessionMap.has(selected)))selectTab(listed.sessions[0]?.id||listed.home?.id||null);
          requestSelection=selected;
          renderSessions(sessions);renderHomeStartFresh(listed.home);const detailID=selected;if(detailID){const cached=historyCache.get(detailID),summary=sessions.find(s=>s.id===detailID)||agentSessionMap.get(detailID);if(typeof renderSandboxPill==="function")renderSandboxPill(summary);
            if(cached)render(cached);else if(renderedSession!==detailID)render(null);
            const hasUnreconciled=forceFullResync.has(detailID)||Boolean(unreconciledSSEMessages.get(detailID)?.size);
            if(!cached?.historyRevision||cached.historyRevision!==summary.historyRevision||hasUnreconciled){
              const q=[];if(cached?.historyRevision&&!hasUnreconciled)q.push(`revision=${encodeURIComponent(cached.historyRevision)}`);
              if(!forceFullResync.has(detailID)){
                const pendingSet=unreconciledSSEMessages.get(detailID);
                const earliestPending=pendingSet?.size?(cached?.messages||[]).find(m=>pendingSet.has(m.id))?.id:null;
                const tailID=earliestPending||(cached?.messages?.length?cached.messages[cached.messages.length-1]?.id:null);
                if(cached?.supportsSeqSync&&typeof cached?.latestSeq==="number")q.push(`afterSeq=${encodeURIComponent(String(cached.latestSeq))}`);
                if(tailID&&cached?.supportsPagedHistory)q.push(`afterMessageID=${encodeURIComponent(tailID)}`);
              }
              const suffix=q.length?`?${q.join("&")}`:"";
              const data=await api(`/api/v1/sessions/${detailID}${suffix}`);if(token!==requestToken||orderRevision!==tabOrderRevision||mascotEpoch!==personalConnectionEpoch)continue;if(selected!==detailID){refreshRequested=true;continue}
              if(data.session)render(cacheSession(data.session));else if(!data.unchanged||!cached)throw new Error("Invalid conversation update")}
            syncWebSSE(detailID,historyCache.get(detailID)||summary);
          }else{stopWebSSE();render(null)}$("historyError").textContent=""}
        catch(error){if(token!==requestToken||selected!==requestSelection||mascotEpoch!==personalConnectionEpoch)continue;
          if(!listedSuccessfully||error.status===401)connection(false);
          $("historyError").textContent=`${listedSuccessfully?"Could not update this conversation":"Could not refresh tabs"}: ${error.message}. Retrying...`;
          // While this browser moves to a new pairing token, the Mac may still refuse it for a moment.
          if(error.status===401&&!tokenHandoff){refreshRequested=false;pair(true)}}}
      })().finally(()=>{refreshTask=null;for(const id of [...sseResyncBuffers.keys()])flushWebResync(id);scheduleRefresh();scheduleUIReload()});return refreshTask}
    // Cantrip Home background runs live in hidden sessions that are never tabs, so their approvals
    // and questions are answered here, in place, against the run's own session.
    const answeredHomeInputs=new Map();
    function renderHomeInputs(entries){const cards=$("homeInputCards"),now=Date.now();
      for(const [id,at] of answeredHomeInputs)if(now-at>60000)answeredHomeInputs.delete(id);
      const items=entries.flatMap(entry=>(entry.requests||[]).map(request=>({entry,request}))).filter(item=>!answeredHomeInputs.has(item.request.id));
      const ids=new Set(items.map(item=>item.request.id)),before=cards.children.length;
      for(const card of Array.from(cards.children))if(!ids.has(card.dataset.id)&&!card.dataset.saving)card.remove();
      for(const {entry,request} of items)if(!Array.from(cards.children).some(card=>card.dataset.id===request.id))cards.append(homeInputCard(entry,request));
      const count=cards.children.length;$("homeInputs").classList.toggle("hidden",!count);
      setText($("homeInputsTitle"),count>1?`Cantrip Home needs your input (${count})`:"Cantrip Home needs your input");
      if(count>before)setText($("homeInputsStatus"),count===1?"A Cantrip Home background run needs your input.":`${count} Cantrip Home requests need your input.`)}
    function homeInputCard(entry,request){const card=document.createElement("section"),status=document.createElement("div"),actions=document.createElement("div");
      card.className="input-card home-input";card.dataset.id=request.id;card.setAttribute("aria-label",`${entry.label}: ${request.title}`);
      const run=document.createElement("span"),title=document.createElement("strong");run.className="muted";run.textContent=`${entry.label} · background run`;title.textContent=request.title;card.append(run,title);
      appendInputDetail(card,request,entry.sessionID);
      status.className="home-input-status";status.setAttribute("role","alert");actions.className="tab-actions";let field=null;
      const button=(label,body,primary)=>{const node=document.createElement("button");node.className=primary?"control primary":"control";node.textContent=label;
        node.onclick=()=>answerHomeInput(entry,request,typeof body==="function"?body():body,card,status);actions.append(node)};
      const input=(type,label)=>{field=document.createElement("input");field.type=type;field.autocomplete="off";field.spellcheck=false;field.setAttribute("aria-label",label);card.append(field)};
      if(request.kind==="approval"){button("Approve once",{decision:"approve"},true);button("Deny",{decision:"deny"})}
      else if(request.kind==="question"){for(const choice of request.choices||[])button(choice,{decision:"submit",text:choice},false);
        if(request.allowsFreeform){input("text",`Answer: ${request.title}`);button("Send",()=>({decision:"submit",text:field.value.trim()}),true)}
        button("Skip",{decision:"cancel"})}
      else if(request.kind==="secret"){input("password","Password or passphrase");button("Submit",()=>({decision:"submit",text:field.value}),true);button("Cancel",{decision:"cancel"})}
      else{if(request.url){const url=safeURL(request.url);if(url?.startsWith("https:")){const link=document.createElement("a");link.href=url;link.textContent="Open sign-in page";link.target="_blank";link.rel="noopener noreferrer";card.append(link)}}
        if(request.code){const code=document.createElement("pre");code.textContent=`Device code: ${request.code}`;card.append(code)}
        button(request.kind==="login"?"I've signed in":"Done on Mac",{decision:"approve"},true);button("Cancel",{decision:"cancel"})}
      card.append(actions,status);return card}
    async function answerHomeInput(entry,request,body,card,status){if(card.dataset.saving)return;
      if(body.decision==="submit"&&!body.text){status.textContent="Enter an answer first.";return}
      const requestToken=token,controls=card.querySelectorAll("button,input");card.dataset.saving="1";for(const control of controls)control.disabled=true;status.textContent="";
      try{await api(`/api/v1/sessions/${entry.sessionID}/input/${request.id}`,{method:"POST",body:JSON.stringify(body)});if(token!==requestToken)return;
        answeredHomeInputs.set(request.id,Date.now());const next=card.nextElementSibling||card.previousElementSibling;card.remove();
        setText($("homeInputsStatus"),`${body.decision==="approve"?"Approved":body.decision==="deny"?"Denied":body.decision==="cancel"?"Skipped":"Answered"}: ${request.title}. The run continues.`);
        if(!$("homeInputCards").children.length)$("homeInputs").classList.add("hidden");else next?.querySelector("button")?.focus()}
      catch(error){if(token===requestToken){delete card.dataset.saving;for(const control of controls)control.disabled=false;status.textContent=`${error.message} Not retried. It refreshes on its own if the run moved on.`}}
      finally{delete body.text;const secret=card.querySelector("input[type=password]");if(secret)secret.value="";refresh()}}
    async function loadOlderMessages(automatically=false){const current=historyCache.get(selected),before=current?.messages[0]?.id;if(loadingHistory||!current?.hasOlderMessages||!before||(automatically&&!canAutomaticallyLoadHistory(current)))return;
      const requestToken=token,orderRevision=tabOrderRevision;let loaded=false;loadingHistory=true;updateHistoryControls(current);
      try{const data=await api(`/api/v1/sessions/${current.id}?before=${encodeURIComponent(before)}`),latest=historyCache.get(current.id);
        if(token!==requestToken||selected!==current.id||orderRevision!==tabOrderRevision||latest?.historyStartID!==data.session.historyStartID||latest?.messages[0]?.id!==before)return;
        const ids=new Set(latest.messages.map(m=>m.id)),page=data.session,received=page.messages.filter(m=>!ids.has(m.id));
        if(!received.length&&page.hasOlderMessages!==false)throw Error("Invalid history page");
        historyPaused.delete(current.id);expandedHistory.add(current.id);
        render(cacheSession({...latest,messages:[...received,...latest.messages],hasOlderMessages:page.hasOlderMessages===true},false),true);$("historyError").textContent="";loaded=true}
      catch(error){if(token===requestToken&&selected===current.id)historyPaused.set(current.id,`Couldn't load older messages: ${error.message}`)}
      finally{loadingHistory=false;updateHistoryControls(historyCache.get(selected));if(loaded)continueHistoryReading(current.id)}}
    $("olderMessages").onclick=()=>loadOlderMessages();
    $("olderHistoryReader").onclick=()=>loadOlderMessages();$("olderHistoryReader").onfocus=()=>loadOlderMessages(true);
    document.addEventListener("visibilitychange",()=>{if(document.hidden){webHiddenAt=Date.now();finishWebReply();if(timer)clearTimeout(timer);timer=null}else if(token){if(selected&&webHiddenAt&&Date.now()-webHiddenAt>=60000)beginWebResync(selected,null);else refresh();webHiddenAt=0}});
    function renderSessions(items){const nav=$("sessions"),previousLeft=nav.scrollLeft,previousTop=nav.scrollTop,selectionChanged=nav.dataset.selected!==(selected||"");
      if(draggedTabID||draggedSectionID||movingTab)return;sessionItems=items;if(typeof drawInspectorCount==="function")drawInspectorCount();
      // Keep existing controls mounted so polling does not interrupt scrolling or keyboard focus.
      const existing=new Map(),headers=new Map(),idleHeaders=new Map();for(const n of nav.children){if(n.dataset.sessionId)existing.set(n.dataset.sessionId,n);else if(n.dataset.idleGroupId)idleHeaders.set(n.dataset.idleGroupId,n);else if(n.dataset.sectionId)headers.set(n.dataset.sectionId,n)}
      const order=sectionedOrder(items),wanted=new Set(order.map(e=>e.item?e.item.id:e.idleGroup?"idle:"+e.idleGroup.id:"section:"+e.group.id));
      for(const n of Array.from(nav.children))if(!wanted.has(n.dataset.sessionId||(n.dataset.idleGroupId?"idle:"+n.dataset.idleGroupId:"section:"+n.dataset.sectionId)))n.remove();
      for(const [index,entry] of order.entries()){if(entry.group){const header=headers.get(entry.group.id)||sectionHeader(entry.group.id);updateSectionHeader(header,entry.group);if(nav.children[index]!==header)nav.insertBefore(header,nav.children[index]||null);continue}
        if(entry.idleGroup){const header=idleHeaders.get(entry.idleGroup.id)||idleGroupHeader(entry.idleGroup.id);updateIdleGroupHeader(header,entry.idleGroup);if(nav.children[index]!==header)nav.insertBefore(header,nav.children[index]||null);continue}
        const item=entry.item;let tab=existing.get(item.id);
        if(!tab){tab=document.createElement("span");tab.dataset.sessionId=item.id;
          const button=document.createElement("button");button.className="session-select";
          if(sidebarLayout){const title=document.createElement("span"),status=document.createElement("span");title.className="session-name";status.className="session-status";button.append(thinkingMascotIndicator(item.isLocalPrivate),hourglassIndicator(),title,status)}
          const close=document.createElement("button");close.className="session-close";tab.append(button,close)}
        tab.className=`session-tab ${item.id===selected?"active":""}${item.isCantripHome?" home-tab":""}${item.parentID?" child-tab":""}`;
        tab.draggable=Boolean(item.supportsTabReordering);
        tab.ondragstart=event=>{if(movingTab||!item.supportsTabReordering){event.preventDefault();return}draggedTabID=item.id;event.dataTransfer.effectAllowed="move";event.dataTransfer.setData("text/plain",`cantrip-tab:${item.id}`)};
        tab.ondragend=()=>{draggedTabID=null;for(const row of nav.children)row.classList.remove("drop-target");refresh()};
        tab.ondragover=event=>{if(draggedTabID&&draggedTabID!==item.id&&item.supportsTabReordering&&!movingTab){event.preventDefault();event.dataTransfer.dropEffect="move";tab.classList.add("drop-target")}};
        tab.ondragleave=()=>tab.classList.remove("drop-target");
        tab.ondrop=event=>{event.preventDefault();tab.classList.remove("drop-target");const id=draggedTabID;draggedTabID=null;
          const source=sessionItems.findIndex(s=>s.id===id),target=sessionItems.findIndex(s=>s.id===item.id);
          if(id&&id!==item.id&&source>=0&&target>=0&&item.supportsTabReordering)moveTab(id,item.id,source<target)};
        tab.onkeydown=event=>{if(!event.altKey||!item.supportsTabReordering)return;const earlier=sidebarLayout?"ArrowUp":"ArrowLeft",later=sidebarLayout?"ArrowDown":"ArrowRight";
          if(event.key===earlier||event.key===later){event.preventDefault();moveTabBy(item.id,event.key===earlier?-1:1)}};
        const button=tab.children[0],waiting=isSessionWaiting(item);tab.dataset.streaming=String(Boolean(item.isStreaming));tab.dataset.waiting=String(waiting);tab.dataset.checks=String(isSessionChecking(item));if(sidebarLayout){syncThinkingMascot(button,item.isLocalPrivate);setText(button.querySelector(".session-name"),item.title);button.dataset.title=item.title;button.dataset.status=progressSummary(item);button.dataset.locked=String(Boolean(item.isLocked))}else{updateStripTabButton(button,item,waiting)}
        // A tab's running background agents: "⚙ 2" beside its name.
        const backgroundCount=Math.max(0,Number(item.backgroundTaskCount)||0);let backgroundBadge=button.querySelector(".session-bg");
        if(backgroundCount){if(!backgroundBadge){backgroundBadge=document.createElement("span");backgroundBadge.className="session-bg";backgroundBadge.setAttribute("role","img")}
          setText(backgroundBadge,`⚙︎${backgroundCount}`);backgroundBadge.setAttribute("aria-label",`, ${backgroundCount} background ${backgroundCount===1?"task":"tasks"} running`);backgroundBadge.title=`${backgroundCount} background ${backgroundCount===1?"task":"tasks"} running`;
          if(button.lastElementChild!==backgroundBadge)button.append(backgroundBadge)}else if(backgroundBadge)backgroundBadge.remove();
        const stackedTitle=(item.child?.stackedOnTitle||"").trim();let stackedBadge=button.querySelector(".child-stacked");
        if(stackedTitle){if(!stackedBadge){stackedBadge=document.createElement("span");stackedBadge.className="child-stacked"}setText(stackedBadge,`stacked on ${stackedTitle}`);stackedBadge.title=`stacked on ${stackedTitle}`;if(!stackedBadge.parentElement)button.append(stackedBadge)}else if(stackedBadge)stackedBadge.remove();
        const childNote=item.parentID?`, child tab of ${item.child?.parentTitle||"another tab"}${stackedTitle?`, stacked on ${stackedTitle}`:""}`:"";let note=button.querySelector(".child-note");if(childNote){if(!note){note=document.createElement("span");note.className="sr-only child-note";button.append(note)}setText(note,childNote)}else if(note)note.remove();
        button.setAttribute("aria-current",item.id===selected?"true":"false");button.onclick=()=>{selectTab(item.id);renderedPayload="";renderProgress(item);refresh()};
        const close=tab.children[1];close.textContent=item.isLocked?"🔒":"×";close.disabled=Boolean(item.isLocked);close.title=item.isMuse?"The Muse tab stays while Muse is on":item.isLocked?"Locked - unlock in tab settings":`Close ${item.title}`;close.setAttribute("aria-label",close.title);close.hidden=Boolean(item.isCantripHome);close.onclick=event=>{event.stopPropagation();closeSession(item.id)};
        let menu=tab.children[2];if(item.supportsTabMetadata){if(!menu){menu=document.createElement("button");menu.className="session-menu";menu.textContent="…";tab.append(menu)}
          menu.title=`Settings for ${item.title}${item.supportsTabReordering?" - drag tabs to reorder":""}`;menu.setAttribute("aria-label",menu.title);menu.onclick=()=>editTab(item)}else if(menu)menu.remove();
        if(nav.children[index]!==tab)nav.insertBefore(tab,nav.children[index]||null)}
      renderProgress(items.find(item=>item.id===selected));if(nav.scrollLeft!==previousLeft)nav.scrollLeft=previousLeft;if(nav.scrollTop!==previousTop)nav.scrollTop=previousTop;nav.dataset.selected=selected||"";
      if(selectionChanged){const active=nav.querySelector(".active");if(active){const bounds=active.getBoundingClientRect(),viewport=nav.getBoundingClientRect();
        if(sidebarLayout){if(bounds.top<viewport.top||bounds.height>viewport.height)nav.scrollTop+=bounds.top-viewport.top;
          else if(bounds.bottom>viewport.bottom)nav.scrollTop+=bounds.bottom-viewport.bottom}
        else if(bounds.left<viewport.left||bounds.width>viewport.width)nav.scrollLeft+=bounds.left-viewport.left;
        else if(bounds.right>viewport.right)nav.scrollLeft+=bounds.right-viewport.right}}}
    $("sessions").addEventListener("wheel",event=>{const nav=$("sessions");
      if(sidebarLayout||event.ctrlKey||event.shiftKey||Math.abs(event.deltaX)>=Math.abs(event.deltaY)||nav.scrollWidth<=nav.clientWidth)return;
      event.preventDefault();const unit=event.deltaMode===1?16:event.deltaMode===2?nav.clientWidth:1;nav.scrollLeft+=event.deltaY*unit
    },{passive:false});
    // Home first, then each section in the Mac's order, then unfiled tabs under "Tabs". In sidebar layout,
    // Active/Busy/Pinned tabs surface cleanly above auto-collapsed Idle (N) disclosures.
    function sectionedOrder(items){if(!tabSections.length){if(!sidebarLayout)return items.map(item=>({item}));const order=[];for(const item of items)if(item.isCantripHome)order.push({item});pushSidebarPartitioned(order,items.filter(item=>!item.isCantripHome),"flat");return order}
      const known=new Set(tabSections.map(section=>section.id)),groups=[],order=[],loose=items.filter(item=>!item.isCantripHome&&!known.has(item.sectionID));
      for(const item of items)if(item.isCantripHome)order.push({item});
      for(const section of tabSections)groups.push({id:section.id,name:section.name,items:items.filter(item=>item.sectionID===section.id)});
      if(loose.length)groups.push({id:looseSectionID,name:"Tabs",items:loose});
      for(const group of groups){order.push({group});const collapsed=collapsedSections.has(group.id);
        if(collapsed){for(const item of group.items)if(item.id===selected||item.isStreaming||item.pendingInputCount>0||isSessionWaiting(item)||isSessionChecking(item))order.push({item})}
        else if(sidebarLayout){pushSidebarPartitioned(order,group.items,group.id)}else{for(const item of group.items)order.push({item})}}
      return order}
    function sectionHeader(id){const header=document.createElement("div"),toggle=document.createElement("button"),name=document.createElement("span"),count=document.createElement("span"),menu=document.createElement("button");
      header.className="section-header";header.dataset.sectionId=id;toggle.type="button";toggle.className="section-toggle";name.className="section-name";count.className="section-count";toggle.append(name,count);
      menu.type="button";menu.className="section-menu";menu.textContent="…";header.append(toggle,menu);
      toggle.onclick=()=>{if(collapsedSections.has(id))collapsedSections.delete(id);else collapsedSections.add(id);
        try{localStorage.setItem(collapsedSectionsKey,JSON.stringify([...collapsedSections]))}catch{}renderSessions(sessionItems)};
      // Sections reorder by dragging their header onto another one (onto Tabs = last), or with Alt+arrows.
      header.ondragstart=event=>{if(movingTab||id===looseSectionID){event.preventDefault();return}draggedSectionID=id;header.classList.add("dragging");
        event.dataTransfer.effectAllowed="move";event.dataTransfer.setData("text/plain",`cantrip-section:${id}`)};
      header.ondragend=()=>{draggedSectionID=null;header.classList.remove("dragging");for(const row of $("sessions").children)row.classList.remove("drop-target");refresh()};
      header.ondragover=event=>{if(!movingTab&&(draggedTabID||draggedSectionID&&draggedSectionID!==id)){event.preventDefault();event.dataTransfer.dropEffect="move";header.classList.add("drop-target")}};
      header.ondragleave=()=>header.classList.remove("drop-target");
      header.ondrop=event=>{event.preventDefault();header.classList.remove("drop-target");const tabID=draggedTabID,sectionID=draggedSectionID;draggedTabID=null;draggedSectionID=null;
        if(tabID)fileTab(tabID,id===looseSectionID?null:id);
        else if(sectionID&&sectionID!==id)moveSectionTo(sectionID,id===looseSectionID?tabSections.length-1:tabSections.findIndex(section=>section.id===id))};
      toggle.onkeydown=event=>{if(!event.altKey||id===looseSectionID)return;const earlier=sidebarLayout?"ArrowUp":"ArrowLeft",later=sidebarLayout?"ArrowDown":"ArrowRight";
        if(event.key===earlier||event.key===later){event.preventDefault();moveSectionBy(id,event.key===earlier?-1:1)}};
      return header}
    function updateSectionHeader(header,group){const collapsed=collapsedSections.has(group.id),toggle=header.children[0],menu=header.children[1];setText(toggle.children[0],`${collapsed?"▸":"▾"} ${group.name}`);setText(toggle.children[1],String(group.items.length));updateSectionWaitingBadge(toggle,group.items);
      const movable=group.id!==looseSectionID&&sectionsSupported,arrows=sidebarLayout?"Alt+ArrowUp Alt+ArrowDown":"Alt+ArrowLeft Alt+ArrowRight";header.draggable=movable;
      if(movable)toggle.setAttribute("aria-keyshortcuts",arrows);else toggle.removeAttribute("aria-keyshortcuts");
      toggle.setAttribute("aria-expanded",String(!collapsed));toggle.title=`${collapsed?"Expand":"Collapse"} ${group.name}${movable?` - drag to reorder sections, or press ${sidebarLayout?"Alt+↑/↓":"Alt+←/→"}`:""}`;
      menu.title=group.id===looseSectionID?"New section":`${group.name} section options`;menu.setAttribute("aria-label",menu.title);menu.onclick=()=>editSection(group)}
    async function fileTab(id,sectionID){if(movingTab||tabSaving)return;movingTab=true;tabOrderRevision++;$("actionError").textContent="";
      try{await api(`/api/v1/sessions/${id}/metadata`,{method:"POST",body:JSON.stringify({sectionID})})}
      catch(error){$("actionError").textContent=`${error.message} Refresh the tabs before trying again.`}
      finally{movingTab=false;refresh()}}
    async function moveSectionTo(id,position){if(movingTab||tabSaving||position<0)return;movingTab=true;tabOrderRevision++;$("actionError").textContent="";
      try{const data=await api(`/api/v1/sections/${id}`,{method:"PATCH",body:JSON.stringify({position})});if(data?.sections)tabSections=data.sections}
      catch(error){$("actionError").textContent=`${error.message} Refresh the tabs before trying again.`}
      finally{movingTab=false;renderSessions(sessionItems);refresh()}}
    async function moveSectionBy(id,offset){const index=tabSections.findIndex(section=>section.id===id);if(index<0||!tabSections[index+offset])return;
      await moveSectionTo(id,index+offset);$("sessions").querySelector(`[data-section-id="${id}"] .section-toggle`)?.focus()}
    let editingSection=null,sectionSaving=false,sectionDeleteArmed=false;
    function editSection(group){editingSection=group;sectionDeleteArmed=false;$("sectionDelete").textContent="Delete Section";const creating=group.id===looseSectionID,index=tabSections.findIndex(section=>section.id===group.id);
      $("sectionEditorTitle").textContent=creating?"New section":"Section";$("sectionName").value=creating?"":group.name;$("sectionSave").textContent=creating?"Create":"Save";
      $("sectionActions").classList.toggle("hidden",creating);$("sectionUp").disabled=index<=0;$("sectionDown").disabled=index<0||index>=tabSections.length-1;
      $("sectionNote").textContent=creating?"Sections show on every device. File a tab from its … menu, or drag it onto a section.":"Drag a section's header to reorder it. Deleting a section moves its tabs back to Tabs.";
      $("sectionError").textContent="";$("sectionEditor").showModal();$("sectionName").focus()}
    async function sectionRequest(work){if(sectionSaving||!editingSection)return;sectionSaving=true;$("sectionError").textContent="";
      for(const button of $("sectionForm").querySelectorAll("button"))button.disabled=true;
      try{await work();$("sectionEditor").close();editingSection=null;tabOrderRevision++;await refresh()}
      catch(error){$("sectionError").textContent=error.message}
      finally{sectionSaving=false;for(const button of $("sectionForm").querySelectorAll("button"))button.disabled=false;
        if(editingSection){const index=tabSections.findIndex(section=>section.id===editingSection.id);$("sectionUp").disabled=index<=0;$("sectionDown").disabled=index<0||index>=tabSections.length-1}}}
    $("sectionForm").onsubmit=event=>{event.preventDefault();const group=editingSection,name=$("sectionName").value;if(!group)return;
      sectionRequest(()=>group.id===looseSectionID?api("/api/v1/sections",{method:"POST",body:JSON.stringify({name})})
        :name===group.name?Promise.resolve():api(`/api/v1/sections/${group.id}`,{method:"PATCH",body:JSON.stringify({name})}))};
    $("sectionNewTab").onclick=()=>{const group=editingSection;sectionRequest(async()=>{const data=await api("/api/v1/sessions",{method:"POST",body:JSON.stringify({sectionID:group.id})});selectTab(data.session.id)})};
    $("sectionUp").onclick=()=>{const group=editingSection,index=tabSections.findIndex(section=>section.id===group?.id);sectionRequest(()=>api(`/api/v1/sections/${group.id}`,{method:"PATCH",body:JSON.stringify({position:index-1})}))};
    $("sectionDown").onclick=()=>{const group=editingSection,index=tabSections.findIndex(section=>section.id===group?.id);sectionRequest(()=>api(`/api/v1/sections/${group.id}`,{method:"PATCH",body:JSON.stringify({position:index+1})}))};
    // A section with tabs asks first (its tabs move back to Tabs; none close); an empty one goes at once.
    $("sectionDelete").onclick=()=>{const group=editingSection;if(!group)return;const count=sessionItems.filter(item=>item.sectionID===group.id).length;
      if(count&&!sectionDeleteArmed){sectionDeleteArmed=true;$("sectionDelete").textContent="Confirm Delete";
        $("sectionNote").textContent=`Delete “${group.name}”? Its ${count===1?"tab moves":count+" tabs move"} back to Tabs; no tabs are closed. Press Confirm Delete to continue.`;return}
      sectionRequest(()=>api(`/api/v1/sections/${group.id}`,{method:"DELETE"}))};
    $("newSection").onclick=()=>editSection({id:looseSectionID,name:"Tabs",items:[]});
    $("sectionCancel").onclick=()=>{$("sectionEditor").close();editingSection=null};
    $("sectionEditor").addEventListener("cancel",event=>{if(sectionSaving)event.preventDefault()});
    $("tabSection").onchange=()=>{const creating=$("tabSection").value==="new";$("tabNewSection").classList.toggle("hidden",!creating);if(creating)$("tabNewSection").focus()};
    let modelEditorState=null;
    function modelInfo(state){return state.data?.models.find(m=>m.id===(state.draft.model||state.data.fileDefaultModel))}
    function modelValidation(state){if(state.usesDefaults)return "";const info=modelInfo(state),draft=state.draft;
      if(draft.model&&!info)return "This model is no longer in the Mac's catalog.";
      if(draft.effort&&!info?.reasoningEfforts?.includes(draft.effort))return "Choose a supported effort or Model default.";
      if(draft.contextTier&&!info?.contextTiers?.includes(draft.contextTier))return "Choose a supported context window or CLI default.";return ""}
    // The draft backend ("mac" follows the Mac's) isn't the saved one. Older Macs and Cantrip Home list no backends.
    function modelBackendChanged(state){return Boolean(state.data?.backends?.length)&&state.backend!==state.savedBackend}
    // A backend without per-tab models (the Mac's Local Model, say) saves only the backend.
    function modelBackendOnly(state){return modelBackendChanged(state)&&Boolean(state.data.unavailableReason)&&!state.data.backendUnavailableReason}
    function modelTokens(value){return `${Number((value/(value>=1000000?1000000:value>=1000?1000:1)).toFixed(3))}${value>=1000000?"M":value>=1000?"k":""}`}
    function modelOptions(id,values,current,defaultLabel,label=value=>value){const select=$(id);select.replaceChildren();
      for(const value of [...new Set(["",...(values||[]),current])]){const option=document.createElement("option");option.value=value;option.textContent=value?label(value):defaultLabel;
        option.disabled=Boolean(value)&&!values?.includes(value);select.append(option)}select.value=current}
    function renderModelSettings(){const state=modelEditorState;if(!state)return;const info=state.data&&modelInfo(state),disabled=state.loading||state.saving,reason=state.data?.unavailableReason;
      const backends=state.data?.backends||[],changed=modelBackendChanged(state),backendOnly=modelBackendOnly(state),backendReason=state.data?.backendUnavailableReason;
      $("modelBackendLabel").classList.toggle("hidden",!backends.length);
      if(backends.length){$("modelBackend").replaceChildren(...[{id:"mac",label:`Mac's backend (${state.data.macBackend})`,available:true},...backends].map(choice=>{
          const option=document.createElement("option");option.value=choice.id;option.textContent=choice.note?`${choice.label} — ${choice.note}`:choice.label;option.disabled=!choice.available;return option}));
        $("modelBackend").value=state.backend}
      $("modelBackend").disabled=disabled||!backends.length||Boolean(backendReason);
      const runsOn=state.backend==="mac"?state.data?.macBackend:backends.find(choice=>choice.id===state.backend)?.label||state.backend;
      $("modelBackendNote").textContent=changed?`The next message runs on ${runsOn} and continues this conversation with the recent history.`:"";$("modelBackendNote").classList.toggle("hidden",!changed);
      $("modelDefaults").checked=state.usesDefaults;$("modelDefaults").disabled=disabled||!state.data||Boolean(reason);$("modelRouting").textContent=state.data?.routingLabel||"";$("modelRouting").classList.toggle("hidden",!state.data?.routingLabel);
      if(state.data){const modelLabel=id=>{const tier=state.data.tiers?.find(item=>item.id===id);if(tier)return `${tier.label} — ${tier.modelLabel}${tier.effort?" · "+tier.effort:""}`;const m=state.data.models.find(item=>item.id===id);return m?.displayName||id};
        modelOptions("modelChoice",state.data.models.map(m=>m.id),state.draft.model,`CLI default (${state.data.fileDefaultModel?modelLabel(state.data.fileDefaultModel):"Auto"})`,modelLabel);
        modelOptions("modelEffort",info?.reasoningEfforts,state.draft.effort,"Model default");
        modelOptions("modelContext",info?.contextTiers,state.draft.contextTier,"CLI default",tier=>{const name=tier==="default"?"Standard":tier==="long_context"?"Long":tier;
          const budget=tier==="default"?info?.defaultContextPromptTokens:tier==="long_context"?info?.longContextPromptTokens:null;return budget?`${name} - ${modelTokens(budget)} input`:name})}
      for(const id of ["modelChoice","modelEffort","modelContext"])$(id).disabled=disabled||!state.data||state.usesDefaults||Boolean(reason);
      $("modelBudget").textContent=info?.contextWindow?`Advertised maximum: ${modelTokens(info.contextWindow)} tokens. Tier values are input budgets, not total context.`:"";
      const invalid=state.data&&!backendOnly&&modelValidation(state);
      $("modelError").textContent=state.loading?"Loading model options...":state.error||backendReason||(backendOnly?"":reason)||invalid||state.data?.catalogError||"";
      $("modelSave").disabled=disabled||!state.data||(Boolean(reason)&&!backendOnly)||Boolean(invalid)||state.needsReload;
      $("modelReload").disabled=disabled;$("modelRefresh").disabled=disabled;$("modelCancel").disabled=state.saving}
    function editModelSettings(item){if(!item)return;if(item.isLocalPrivate){editPrivateSettings(item);return}modelEditorState={id:item.id,token,data:null,draft:null,usesDefaults:true,backend:"mac",savedBackend:"mac",loading:false,saving:false,error:"",needsReload:false};
      $("modelTabTitle").textContent=item.title;$("modelEditor").showModal();loadModelSettings(true);if(typeof loadTabSandbox==="function")loadTabSandbox(item.id);loadFallback();loadTiers()}
    // `backend` shows the tab as it would be there (nothing saved; Save keeps the loaded revision). A reload without one returns to the saved backend.
    async function loadModelSettings(replaceDraft=false,refreshModels=false,backend=null){const state=modelEditorState;if(!state||state.loading||state.saving)return;state.loading=true;if(backend)state.backend=backend;renderModelSettings();
      const current=()=>modelEditorState===state&&token===state.token;
      const path=refresh=>{const query=[backend&&`backend=${encodeURIComponent(backend)}`,refresh&&"refresh=true"].filter(Boolean).join("&");return `/api/v1/sessions/${state.id}/model-settings${query?"?"+query:""}`};
      try{let data=await api(path(refreshModels));if(!current())return;
        const revision=replaceDraft&&!backend?data.revision:state.data?.revision||data.revision;
        for(let attempt=0;data.isRefreshing&&attempt<30;attempt++){await new Promise(resolve=>setTimeout(resolve,1000));if(!current())return;
          data=await api(path(false));if(!current())return}
        if(data.revision!==revision)throw Error("Model settings changed on another device. Reload before saving.");
        if(data.isRefreshing)throw Error("Model lookup is still running. Reload in a moment.");
        state.data=data;if(replaceDraft){state.draft={...data.selection};state.usesDefaults=data.usesDefaults;if(!backend)state.backend=state.savedBackend=data.ownBackend??"mac"}state.error="";state.needsReload=false;if(refreshModels)loadTiers()}
      catch(error){if(current()){state.error=`${error.message} Reload settings before saving.`;state.needsReload=true}}
      finally{if(current()){state.loading=false;renderModelSettings()}}}
    // The Mac-wide fallbacks save as soon as they change, apart from this tab's Save.
    let fallbackState=null,fallbackSaving=false,fallbackFocus=null;
    async function loadFallback(){try{fallbackState=await api("/api/v1/usage-fallback");$("fallbackError").textContent=""}catch{fallbackState=null}renderFallback()}
    function renderFallback(){const data=fallbackState;$("fallbackBox").classList.toggle("hidden",!data);if(!data)return;
      // Each backup is a backend with its model and effort; a backend can be listed again with another model.
      const entries=(data.entries||(data.backends||[]).map(backend=>({backend}))).map(item=>({backend:item.backend,model:item.model||"",effort:item.effort||""})),
        choices=[...data.choices,...(data.primaryChoice?[data.primaryChoice]:[])],choiceFor=id=>choices.find(choice=>choice.id===id),
        label=id=>choiceFor(id)?.label||id,runs=(id,model)=>model||choiceFor(id)?.defaultModelID||"",
        taken=(id,except)=>new Set(entries.filter((item,i)=>i!==except&&item.backend===id).map(item=>runs(id,item.model))
          .concat(id===data.primary?[runs(id,"")]:[])),
        freeModel=(id,except)=>{const used=taken(id,except);if(!used.has(runs(id,"")))return "";return choiceFor(id)?.models?.map(item=>item.id).find(model=>!used.has(model))},
        // Macs from before entries take the order as backends.
        save=next=>saveFallback(data.entries?{entries:next}:{backends:next.map(item=>item.backend)});
      $("fallbackList").replaceChildren(...entries.map((entry,index)=>{const id=entry.backend,row=document.createElement("li"),name=document.createElement("span");
        const shown=(data.entries||[])[index]||{},title=shown.label||label(id);
        name.textContent=shown.limitedUntilLabel?`${title} (at its limit until ${shown.limitedUntilLabel})`:title;row.append(name);
        // The backup's model and effort, from the backend's own lists ("" = its default), without
        // a model another entry of the backend already runs.
        const choice=choiceFor(id);
        if(choice?.models&&data.entries){const setEntry=(model,effort)=>{fallbackFocus=null;save(entries.map((item,i)=>i===index?{backend:id,model,effort}:item))};
          const used=taken(id,index),model=document.createElement("select"),models=choice.models.filter(item=>item.id===entry.model||!used.has(item.id));
          model.setAttribute("aria-label",`${id} backup ${index+1} model`);model.disabled=fallbackSaving;
          if(!entry.model||!used.has(runs(id,"")))model.append(new Option(choice.defaultModel?`Default (${choice.defaultModel})`:"Default model",""));
          model.append(...models.map(item=>new Option(item.label,item.id)));
          if(entry.model&&!choice.models.some(item=>item.id===entry.model))model.append(new Option(`${entry.model} (not offered now)`,entry.model));
          model.value=entry.model;model.onchange=()=>setEntry(model.value,"");row.append(model);
          const efforts=(entry.model?choice.models.find(item=>item.id===entry.model)?.efforts:choice.defaultEfforts)||[];
          if(efforts.length){const effort=document.createElement("select");effort.setAttribute("aria-label",`${id} backup ${index+1} effort`);effort.disabled=fallbackSaving;
            effort.append(new Option("Default effort",""),...efforts.map(value=>new Option(value,value)));effort.value=entry.effort;
            effort.onchange=()=>setEntry(entry.model,effort.value);row.append(effort)}}
        const moved=offset=>{const next=[...entries];[next[index],next[index+offset]]=[next[index+offset],next[index]];return next},buttons={};
        for(const [action,text,aria,disabled,next,to] of [["up","↑",`Try ${title} earlier`,index===0,()=>moved(-1),index-1],
            ["down","↓",`Try ${title} later`,index===entries.length-1,()=>moved(1),index+1],["remove","Remove",`Remove ${title}`,false,()=>entries.filter((other,i)=>i!==index),null]]){
          const button=document.createElement("button");button.type="button";button.className="control";button.textContent=text;button.setAttribute("aria-label",aria);
          button.disabled=fallbackSaving||disabled;button.onclick=()=>{fallbackFocus=to===null?null:{index:to,action};save(next())};row.append(button);buttons[action]=button}
        // Keep focus on the moved backup; at the end of the list, on its other arrow.
        if(!fallbackSaving&&fallbackFocus?.index===index){const target=[buttons[fallbackFocus.action],buttons.up,buttons.down].find(button=>!button.disabled);fallbackFocus=null;if(target)setTimeout(()=>target.focus?.())}
        return row}));
      const add=$("fallbackAdd"),addable=choices.filter(choice=>freeModel(choice.id)!==undefined);
      add.replaceChildren(new Option(entries.length?"Choose a backend…":"Off — choose a backend…",""),...addable.map(choice=>
        new Option(choice.id===data.primary||entries.some(item=>item.backend===choice.id)?`${choice.id} with another model`:choice.label,choice.id)));
      add.value="";add.disabled=fallbackSaving||!addable.length;
      const limited=[...data.limited.map(item=>`${item.backend} until ${item.untilLabel}`),
        ...(data.limitedModels||[]).map(item=>`${item.backend} ${item.label} until ${item.untilLabel}`)];
      $("fallbackStatus").textContent=limited.length?`At its usage limit: ${limited.join(", ")}.`
        :entries.length?"New messages from every tab move there until the limit resets. Where a backend's models have their own limits, only that model is skipped. Council seats and Private Local tabs don't switch.":"Off: a usage limit stops the run with the error.";
      $("fallbackReset").classList.toggle("hidden",!limited.length);
      add.onchange=()=>{const id=add.value,model=id?freeModel(id):undefined;if(model!==undefined)save([...entries,{backend:id,model,effort:""}])}}
    async function saveFallback(body){if(!fallbackState||fallbackSaving)return;fallbackSaving=true;renderFallback();
      try{fallbackState=await api("/api/v1/usage-fallback",{method:"POST",body:JSON.stringify({...body,revision:fallbackState.revision})});$("fallbackError").textContent=""}
      catch(error){$("fallbackError").textContent=error.message;await loadFallback()}
      finally{fallbackSaving=false;renderFallback()}}
    $("fallbackReset").onclick=()=>saveFallback({resetLimits:true});
    // Mac-wide model tiers: each backend's models for fast, standard and deep, first choice first,
    // saved as soon as they change, apart from this tab's Save.
    let tierState=null,tierSaving=false,tierBackendID="";
    async function loadTiers(){try{tierState=await api("/api/v1/model-tiers");$("tierError").textContent=""}catch{tierState=null}renderTiers()}
    function renderTiers(){const data=tierState;$("tierBox").classList.toggle("hidden",!data);if(!data)return;
      const backends=data.backends||[];
      if(!backends.some(item=>item.id===tierBackendID))tierBackendID=(backends.find(item=>item.id===fallbackState?.primary)||backends[0])?.id||"";
      const pick=$("tierBackend");pick.replaceChildren(...backends.map(item=>new Option(item.label,item.id)));pick.value=tierBackendID;pick.disabled=tierSaving;
      $("tierResetAll").disabled=tierSaving;const backend=backends.find(item=>item.id===tierBackendID);
      if(!backend){$("tierCells").replaceChildren();return}
      // Copilot's token prices show next to each model.
      const info=id=>backend.models.find(item=>item.id===id),
        name=id=>{const model=info(id);return model?(model.price?`${model.label} — ${model.price}`:model.label):`${id} (not offered now)`};
      $("tierCells").replaceChildren(...backend.cells.map(cell=>{const box=document.createElement("div"),head=document.createElement("strong"),list=document.createElement("ol");
        const choices=cell.choices.map(item=>({model:item.model,effort:item.effort||""})),save=next=>saveTiers({backend:backend.id,tier:cell.tier,choices:next});
        head.textContent=`${cell.label}: runs ${cell.model?(info(cell.model)?.label||cell.model):"the default model"}${cell.effort?" · "+cell.effort:""}`;
        list.className="fallback-list";
        list.append(...choices.map((choice,index)=>{const row=document.createElement("li"),model=document.createElement("select");
          model.setAttribute("aria-label",`${cell.label} model ${index+1}`);model.disabled=tierSaving;
          const ids=backend.models.map(item=>item.id).filter(id=>id===choice.model||!choices.some(other=>other.model===id));
          if(!info(choice.model))ids.unshift(choice.model);
          model.append(...ids.map(id=>new Option(name(id),id)));model.value=choice.model;
          model.onchange=()=>save(choices.map((item,i)=>i===index?{model:model.value,effort:""}:item));row.append(model);
          const efforts=info(choice.model)?.efforts||[];
          if(efforts.length){const effort=document.createElement("select");effort.setAttribute("aria-label",`${cell.label} model ${index+1} effort`);effort.disabled=tierSaving;
            effort.append(new Option("Model default",""),...efforts.map(value=>new Option(value,value)));effort.value=choice.effort;
            effort.onchange=()=>save(choices.map((item,i)=>i===index?{model:item.model,effort:effort.value}:item));row.append(effort)}
          const moved=offset=>{const next=[...choices];[next[index],next[index+offset]]=[next[index+offset],next[index]];return next};
          for(const [text,aria,disabled,next] of [["↑",`Try ${name(choice.model)} earlier`,index===0,()=>moved(-1)],
              ["↓",`Try ${name(choice.model)} later`,index===choices.length-1,()=>moved(1)],
              ["Remove",`Remove ${name(choice.model)}`,choices.length===1,()=>choices.filter((other,i)=>i!==index)]]){
            const button=document.createElement("button");button.type="button";button.className="control";button.textContent=text;button.setAttribute("aria-label",aria);
            button.disabled=tierSaving||disabled;button.onclick=()=>save(next());row.append(button)}
          return row}));
        box.append(head,list);
        const free=backend.models.filter(item=>!choices.some(choice=>choice.model===item.id));
        if(choices.length<5&&free.length){const add=document.createElement("select");add.setAttribute("aria-label",`Add a model to ${cell.label}`);add.disabled=tierSaving;
          add.append(new Option("Add a model…",""),...free.map(item=>new Option(name(item.id),item.id)));add.value="";
          add.onchange=()=>{if(add.value)save([...choices,{model:add.value,effort:""}])};box.append(add)}
        if(!cell.isDefault){const reset=document.createElement("button");reset.type="button";reset.className="control";reset.textContent=`Reset ${cell.label}`;
          reset.disabled=tierSaving;reset.onclick=()=>saveTiers({backend:backend.id,tier:cell.tier,reset:true});box.append(reset)}
        if(cell.note){const note=document.createElement("span");note.className="muted";note.textContent=`Now: ${cell.note}.`;box.append(note)}
        return box}))}
    async function saveTiers(body){if(!tierState||tierSaving)return;tierSaving=true;renderTiers();
      try{tierState=await api("/api/v1/model-tiers",{method:"POST",body:JSON.stringify({...body,revision:tierState.revision})});$("tierError").textContent="";loadFallback()}
      catch(error){$("tierError").textContent=error.message;await loadTiers()}
      finally{tierSaving=false;renderTiers()}}
    $("tierBackend").onchange=()=>{tierBackendID=$("tierBackend").value;renderTiers()};
    $("tierResetAll").onclick=()=>saveTiers({reset:true});
    $("modelCancel").onclick=()=>{if(modelEditorState?.saving)return;$("modelEditor").close();modelEditorState=null};
    $("modelEditor").addEventListener("cancel",event=>{if(modelEditorState?.saving)event.preventDefault();else modelEditorState=null});
    $("modelReload").onclick=()=>loadModelSettings(true);$("modelRefresh").onclick=()=>{const state=modelEditorState;loadModelSettings(!state?.data,true,state&&modelBackendChanged(state)?state.backend:null)};
    $("modelBackend").onchange=()=>{const state=modelEditorState;if(!state?.data||state.loading||state.saving){renderModelSettings();return}loadModelSettings(true,false,$("modelBackend").value)};
    $("modelDefaults").onchange=()=>{const state=modelEditorState;if(!state?.data)return;state.usesDefaults=$("modelDefaults").checked;if(state.usesDefaults)state.draft={...state.data.defaults};renderModelSettings()};
    $("modelChoice").onchange=()=>{const state=modelEditorState;if(!state?.data)return;state.draft.model=$("modelChoice").value;state.draft.effort="";
      state.draft.contextTier=modelInfo(state)?.contextTiers?.includes("default")?"default":"";renderModelSettings()};
    $("modelEffort").onchange=()=>{if(modelEditorState?.draft){modelEditorState.draft.effort=$("modelEffort").value;renderModelSettings()}};
    $("modelContext").onchange=()=>{if(modelEditorState?.draft){modelEditorState.draft.contextTier=$("modelContext").value;renderModelSettings()}};
    $("modelForm").onsubmit=async event=>{event.preventDefault();const state=modelEditorState;
      if(!state?.data||state.loading||state.saving||state.needsReload||token!==state.token)return;const backendOnly=modelBackendOnly(state);if(!backendOnly&&modelValidation(state))return;
      // `backend` only when it changed: a name, or null to follow the Mac's.
      const backend=modelBackendChanged(state)?{backend:state.backend==="mac"?null:state.backend}:{};
      const body=backendOnly?{revision:state.data.revision,...backend}:{revision:state.data.revision,usesDefaults:state.usesDefaults,...(state.usesDefaults?{}:state.draft),...backend};
      state.saving=true;renderModelSettings();
      try{await api(`/api/v1/sessions/${state.id}/model-settings`,{method:"POST",body:JSON.stringify(body)});
        if(modelEditorState===state&&token===state.token){$("modelEditor").close();modelEditorState=null;await refresh()}}
      catch(error){if(modelEditorState===state){state.error=`${error.message} The change may have reached Cantrip. Reload settings before retrying.`;state.needsReload=true}}
      finally{if(modelEditorState===state){state.saving=false;renderModelSettings()}}};
    let editingTab=null,tabSaving=false;
    function editTab(item){editingTab=item;$("tabName").value=item.customTitle||item.title;$("tabLocked").checked=Boolean(item.isLocked);$("tabLocked").disabled=Boolean(item.isLocalPrivate||item.isMuse);$("tabMergeIdle").checked=Boolean(item.mergeChildTabsWhenIdle);$("tabMergeIdleLabel").classList.toggle("hidden",!item.supportsChildTabs);$("tabModelSettings").textContent=item.isLocalPrivate?"Private Local Settings":"Model Settings";$("tabModelSettings").classList.toggle("hidden",Boolean(item.isMuse));$("tabStartFresh").classList.toggle("hidden",!item.supportsStartFresh);$("tabStartFresh").disabled=Boolean(item.isStreaming||item.queuedCount);$("tabError").textContent=item.isLocalPrivate?"Permanent self-hosted-model tab. History is saved and available remotely.":item.isMuse?"Your Muse chat. What you send here goes to your Muse; the tab stays while Muse is on.":"";updateTabMoveControls();
      const picker=$("tabSection"),choices=[["","Tabs"],...tabSections.map(section=>[section.id,section.name]),["new","New section…"]];picker.replaceChildren(...choices.map(([value,label])=>{const option=document.createElement("option");option.value=value;option.textContent=label;return option}));
      picker.value=tabSections.some(section=>section.id===item.sectionID)?item.sectionID:"";$("tabNewSection").value="";$("tabNewSection").classList.add("hidden");$("tabSectionLabel").classList.toggle("hidden",!(sectionsSupported&&item.supportsTabSections));showTabDevices(item);$("tabEditor").showModal();$("tabName").focus();$("tabName").select()}\(RemoteControlServer.webAppDeviceScript)
    function updateTabMoveControls(){const index=sessionItems.findIndex(s=>s.id===editingTab?.id);
      $("tabMoveControls").classList.toggle("hidden",!editingTab?.supportsTabReordering);
      $("tabMoveEarlier").textContent=sidebarLayout?"Move up":"Move left";$("tabMoveLater").textContent=sidebarLayout?"Move down":"Move right";
      $("tabMoveEarlier").disabled=movingTab||tabSaving||index<=0;$("tabMoveLater").disabled=movingTab||tabSaving||index<0||index>=sessionItems.length-1}
    $("tabMoveEarlier").onclick=()=>{if(editingTab)moveTabBy(editingTab.id,-1)};
    $("tabMoveLater").onclick=()=>{if(editingTab)moveTabBy(editingTab.id,1)};
    $("tabModelSettings").onclick=()=>{if(editingTab&&!tabSaving&&!movingTab){const item=editingTab;$("tabEditor").close();editingTab=null;editModelSettings(item)}};
    $("tabStartFresh").onclick=async()=>{if(!editingTab||tabSaving||movingTab)return;const item=editingTab;tabSaving=true;$("tabStartFresh").disabled=true;$("tabError").textContent="";
      try{await startFresh(item.id);if(editingTab===item){$("tabEditor").close();editingTab=null}}
      catch(error){$("tabError").textContent=`Start Fresh failed: ${error.message}`}
      finally{tabSaving=false;$("tabStartFresh").disabled=false}};
    async function startFresh(id){await api(`/api/v1/sessions/${id}/start-fresh`,{method:"POST"});renderedPayload="";await refresh()}
    // Start Fresh for Home's chat, shown while it's open (tabs have it in their … menu).
    function renderHomeStartFresh(home){const button=$("homeStartFresh");button.classList.toggle("hidden",!(home&&selected===home.id&&home.supportsStartFresh));
      if(!button.dataset.starting)button.disabled=Boolean(home?.isStreaming||home?.queuedCount)}
    $("homeStartFresh").onclick=async()=>{const button=$("homeStartFresh");if(button.disabled||!selected)return;button.disabled=true;button.dataset.starting="1";$("actionError").textContent="";
      try{await startFresh(selected)}catch(error){$("actionError").textContent=`Start Fresh failed: ${error.message}`}finally{delete button.dataset.starting;button.disabled=false;refresh()}};
    function appendContinue(row,session,messageID){const actions=document.createElement("div"),button=document.createElement("button");actions.className="error-actions";button.className="control";button.textContent="Continue";button.title="Pick this task up from where it stopped";
      button.onclick=async()=>{button.disabled=true;$("actionError").textContent="";try{await api(`/api/v1/sessions/${session.id}/resume`,{method:"POST",body:JSON.stringify({messageID})});await refresh()}catch(error){$("actionError").textContent=`Continue failed: ${error.message}`;button.disabled=false}};
      actions.append(button);row.append(actions)}
    // Delete removes the prompt and its reply everywhere the Mac keeps them (POST …/delete-message).
    function canDeleteMessage(session,message){return Boolean(session?.supportsDeleteMessage)&&!session.isStreaming&&["user","assistant","error"].includes(message.role)&&!message.isPreview}
    \(RemoteControlServer.webAppReplyScript)
    \(RemoteControlServer.webAppActivityScript)
    \(RemoteControlServer.webAppCheckpointScript)
    function appendErrorRecovery(row,session){const note=document.createElement("p"),actions=document.createElement("div"),fresh=document.createElement("button"),model=document.createElement("button"),busy=Boolean(session.isStreaming||session.queuedCount);
      note.className="muted";note.textContent="This error happened twice in a row. Start fresh to drop the earlier context, or try another model.";actions.className="error-actions";
      fresh.className="control";fresh.textContent="Start Fresh";fresh.disabled=busy;model.className="control";model.textContent=session.isLocalPrivate?"Private Local Settings":"Change Model";model.disabled=busy;
      fresh.onclick=async()=>{fresh.disabled=true;$("actionError").textContent="";try{await startFresh(session.id)}catch(error){$("actionError").textContent=`Start Fresh failed: ${error.message}`;fresh.disabled=false}};
      model.onclick=()=>editModelSettings(session);actions.append(fresh,model);row.append(note,actions)}
    $("tabMacAccess").onclick=()=>{if(tabSaving||movingTab)return;$("tabEditor").close();editingTab=null;openDesktop()};
    $("tabCancel").onclick=()=>{$("tabEditor").close();editingTab=null};
    $("tabEditor").addEventListener("cancel",event=>{if(tabSaving||movingTab)event.preventDefault()});
    $("tabForm").onsubmit=async event=>{event.preventDefault();if(!editingTab||tabSaving||movingTab)return;const item=editingTab,body={};
      if($("tabName").value!==(item.customTitle||item.title))body.customTitle=$("tabName").value;
      if($("tabLocked").checked!==Boolean(item.isLocked))body.isLocked=$("tabLocked").checked;
      if(item.supportsChildTabs&&$("tabMergeIdle").checked!==Boolean(item.mergeChildTabsWhenIdle))body.mergeChildTabsWhenIdle=$("tabMergeIdle").checked;
      const pickedSection=$("tabSectionLabel").classList.contains("hidden")?null:$("tabSection").value,currentSection=tabSections.some(section=>section.id===item.sectionID)?item.sectionID:"";
      if(pickedSection!==null&&pickedSection!=="new"&&pickedSection!==currentSection)body.sectionID=pickedSection||null;
      const newSectionName=pickedSection==="new"?$("tabNewSection").value:null;
      if(!Object.keys(body).length&&newSectionName===null){$("tabEditor").close();return}tabSaving=true;$("tabSave").disabled=true;$("tabCancel").disabled=true;updateTabMoveControls();
      try{if(newSectionName!==null){const created=await api("/api/v1/sections",{method:"POST",body:JSON.stringify({name:newSectionName})});body.sectionID=created.section.id;tabSections=created.sections}
        await api(`/api/v1/sessions/${item.id}/metadata`,{method:"POST",body:JSON.stringify(body)});$("tabEditor").close();editingTab=null;tabOrderRevision++;await refresh()}
      catch(error){$("tabError").textContent=`${error.message} Refresh the session if the result is uncertain.`}
      finally{tabSaving=false;$("tabSave").disabled=false;$("tabCancel").disabled=false;updateTabMoveControls()}};
    function moveTabBy(id,offset){const index=sessionItems.findIndex(s=>s.id===id),target=sessionItems[index+offset];if(index>=0&&target?.supportsTabReordering)moveTab(id,target.id,offset>0)}
    async function moveTab(id,targetID,after){if(movingTab||tabSaving)return;movingTab=true;tabOrderRevision++;const requestToken=token;
      $("actionError").textContent="";$("tabError").textContent="";$("tabSave").disabled=true;$("tabCancel").disabled=true;updateTabMoveControls();
      try{const data=await api(`/api/v1/sessions/${id}/move`,{method:"POST",body:JSON.stringify({targetID,placement:after?"after":"before"})});
        if(token===requestToken){movingTab=false;if(data.sections)tabSections=data.sections;renderSessions(data.sessions)}}
      catch(error){if(token===requestToken){const message=`${error.message} Refresh the tabs before trying again; the move may have reached Cantrip.`;$("actionError").textContent=message;$("tabError").textContent=message}}
      finally{movingTab=false;$("tabSave").disabled=false;$("tabCancel").disabled=false;updateTabMoveControls();refresh()}}
    let privateEditorState=null;
    function privateBusy(busy){for(const element of $("privateForm").elements)element.disabled=busy;
      $("privateSave").disabled=busy||!privateEditorState?.data||Boolean(privateEditorState?.data?.unavailableReason)||Boolean(privateEditorState?.needsReload)}
    function privateAPIChanged(){const openAI=$("privateAPI").value==="openai";
      $("privateURLLabel").textContent=openAI?"Self-hosted server base URL (ending in /v1)":"Self-hosted Ollama server URL";
      $("privateURL").placeholder=openAI?"https://your-llm-server/v1":"https://your-llm-server/"}
    $("privateAPI").onchange=privateAPIChanged;
    function editPrivateSettings(item){privateEditorState={id:item.id,token,data:null,saving:false,needsReload:false};
      $("privateEditor").showModal();loadPrivateSettings()}
    async function loadPrivateSettings(){const state=privateEditorState;if(!state||state.saving)return;privateBusy(true);
      try{const data=await api(`/api/v1/sessions/${state.id}/private-settings`);if(privateEditorState!==state||token!==state.token)return;
        state.data=data;state.needsReload=false;const c=data.configuration;$("privateAPI").value=c.api||"ollama";privateAPIChanged();$("privateURL").value=c.baseURL;$("privateModel").value=c.model;$("privateContext").value=c.contextWindow;$("privatePrompt").value=c.systemPrompt;$("privateModels").replaceChildren();$("privateError").textContent=data.unavailableReason||"";
        state.servers=c.tools?c.tools.servers??null:null;state.serversTouched=false;$("privateTools").hidden=!c.tools;$("privateToolsOn").checked=Boolean(c.tools?.enabled);if(c.tools)loadPrivateTools(false)}
      catch(error){if(privateEditorState===state){state.needsReload=true;$("privateError").textContent=error.message}}
      finally{if(privateEditorState===state)privateBusy(false)}}
    $("privateReload").onclick=loadPrivateSettings;
    function privateToolDetail(s){if(s.problem)return s.problem;if(!s.tools.length)return "No read-only tools.";
      return `${s.tools.length} read-only tool${s.tools.length===1?"":"s"}, ${s.onDemand?"loaded when needed":"always offered"} (about ${s.tokens} tokens)${s.excluded.length?`, ${s.excluded.length} left out`:""}${s.service?`. Sends queries to ${s.service}.`:". Runs on the Mac and may reach its own service."}`}
    async function loadPrivateTools(refresh){const state=privateEditorState;if(!state)return;const box=$("privateToolServers");box.textContent="Listing tools…";
      try{const data=await api(`/api/v1/sessions/${state.id}/private-tools${refresh?"?refresh=1":""}`);if(privateEditorState!==state)return;state.toolServers=data.servers;box.replaceChildren();
        for(const s of data.servers){const row=document.createElement("div");const label=document.createElement("label");label.className="private-check";const box2=document.createElement("input");box2.type="checkbox";box2.dataset.server=s.name;
          const usable=!s.blocked&&s.tools.length>0;box2.disabled=!usable;box2.checked=usable&&(state.servers===null||state.servers.includes(s.name));box2.onchange=()=>{state.serversTouched=true};
          label.append(box2,document.createTextNode(" "+s.name));const detail=document.createElement("div");detail.className="muted";detail.textContent=privateToolDetail(s);row.append(label,detail);
          if(s.tools.length){const more=document.createElement("details");const summary=document.createElement("summary");summary.textContent=`Allowed tools (${s.tools.length})`;const list=document.createElement("code");list.textContent=s.tools.join(", ")+(s.excluded.length?` — left out: ${s.excluded.join(", ")}`:"");more.append(summary,list);row.append(more)}
          box.append(row)}}
      catch(error){if(privateEditorState===state)box.textContent=error.message}}
    $("privateToolsRefresh").onclick=()=>loadPrivateTools(true);
    $("privateRefresh").onclick=async()=>{const state=privateEditorState;if(!state?.data||state.saving)return;privateBusy(true);
      try{const data=await api(`/api/v1/sessions/${state.id}/private-models?baseURL=${encodeURIComponent($("privateURL").value)}&api=${encodeURIComponent($("privateAPI").value)}`);if(privateEditorState!==state||token!==state.token)return;
        $("privateModels").replaceChildren();for(const model of data.models){const option=document.createElement("option");option.value=model;$("privateModels").append(option)}
        $("privateError").textContent=data.models.length?"Server models loaded. Choose an installed model.":"No self-hosted models installed. Install or load one on the selected server."}
      catch(error){if(privateEditorState===state)$("privateError").textContent=error.message}finally{if(privateEditorState===state)privateBusy(false)}};
    $("privateCancel").onclick=()=>{if(privateEditorState?.saving)return;$("privateEditor").close();privateEditorState=null};
    $("privateEditor").addEventListener("cancel",event=>{if(privateEditorState?.saving)event.preventDefault();else privateEditorState=null});
    $("privateForm").onsubmit=async event=>{event.preventDefault();const state=privateEditorState;if(!state?.data||state.saving||state.needsReload||token!==state.token)return;
      const configuration={api:$("privateAPI").value,baseURL:$("privateURL").value,model:$("privateModel").value,contextWindow:Number($("privateContext").value),systemPrompt:$("privatePrompt").value};
      if(state.data.configuration.tools){const tools={enabled:$("privateToolsOn").checked};const servers=state.serversTouched?[...$("privateToolServers").querySelectorAll("input[data-server]")].filter(box=>box.checked).map(box=>box.dataset.server):state.servers;if(servers!==null)tools.servers=servers;configuration.tools=tools}
      state.saving=true;privateBusy(true);
      try{await api(`/api/v1/sessions/${state.id}/private-settings`,{method:"POST",body:JSON.stringify({revision:state.data.revision,configuration})});
        if(privateEditorState===state&&token===state.token){$("privateEditor").close();privateEditorState=null;await refresh()}}
      catch(error){if(privateEditorState===state){state.needsReload=true;$("privateError").textContent=`${error.message} The change may have reached Cantrip. Reload settings before retrying.`}}
      finally{if(privateEditorState===state){state.saving=false;privateBusy(false)}}};
    let inputState=null;
    function closeInputs(){if(inputState?.saving)return;if(inputState?.timer)clearTimeout(inputState.timer);inputState=null;$("inputCards").replaceChildren();$("inputEditor").close()}
    function showInputs(sessionID){const id=typeof sessionID==="string"?sessionID:selected;if(!id)return;inputState={id,token,saving:false,timer:null};$("inputCards").replaceChildren();$("inputError").textContent="";$("inputEditor").showModal();loadInputs()}
    async function loadInputs(){const state=inputState;if(!state||state.saving)return;if(state.timer)clearTimeout(state.timer);
      try{const data=await api(`/api/v1/sessions/${state.id}/input`);if(inputState!==state||token!==state.token)return;
        const requests=data.requests.filter(r=>r.kind==="secret"),cards=$("inputCards"),ids=new Set(requests.map(r=>r.id));
        for(const card of Array.from(cards.children))if(!ids.has(card.dataset.id))card.remove();
        for(const request of requests){if(Array.from(cards.children).some(card=>card.dataset.id===request.id))continue;
          const card=document.createElement("section");card.className="input-card";card.dataset.id=request.id;
          const title=document.createElement("strong"),source=document.createElement("span"),detail=document.createElement("pre");
          title.textContent=request.title;source.textContent=request.source;detail.textContent=request.detail;card.append(title,source,detail);
          const field=document.createElement("input");field.type="password";field.autocomplete="off";field.spellcheck=false;
          field.setAttribute("aria-label","Password or passphrase");card.append(field);
          const actions=document.createElement("div");actions.className="tab-actions";
          for(const [label,decision] of [["Cancel","cancel"],["Submit","submit"]]){
            const button=document.createElement("button");button.className="control";button.textContent=label;button.onclick=()=>respondInput(state,request,decision,field);actions.append(button)}
          card.append(actions);cards.append(card)}
        if(!requests.length)$("inputError").textContent="No password is pending. Return to chat for questions and other actions."}
      catch(error){if(inputState===state)$("inputError").textContent=error.message}
      finally{if(inputState===state&&token===state.token)state.timer=setTimeout(loadInputs,2000)}}
    async function respondInput(state,request,decision,field){if(state!==inputState||token!==state.token||state.saving)return;
      const body={decision};if(decision==="submit"){body.text=field.value;if(!body.text)return}if(field)field.value="";
      state.saving=true;for(const control of $("inputEditor").querySelectorAll("button,input,select"))control.disabled=true;
      try{await api(`/api/v1/sessions/${state.id}/input/${request.id}`,{method:"POST",body:JSON.stringify(body)});
        if(inputState===state)$("inputError").textContent="Response submitted."}
      catch(error){if(inputState===state)$("inputError").textContent=`${error.message} Not retried. Reload the pending requests before responding again.`}
      finally{delete body.text;state.saving=false;for(const control of $("inputEditor").querySelectorAll("button,input,select"))control.disabled=false;if(inputState===state){loadInputs();refresh()}}}
    $("inputBanner").onclick=showInputs;$("inputReload").onclick=loadInputs;$("inputDone").onclick=closeInputs;
    $("inputEditor").addEventListener("cancel",event=>{if(inputState?.saving)event.preventDefault();else closeInputs()});
    let chatInputReply=null,chatInputSaving=false;
    // Questions read like replies. Their Mac images sit in one compact row so the answers stay in reach;
    // a bold or heading label right above an image ("**Light — before**") becomes its caption.
    function appendInputDetail(card,request,sessionID){
      if(request.kind!=="question"){if(request.detail){const pre=document.createElement("pre");pre.textContent=request.detail;card.append(pre)}return}
      const images=request.images||[],byID=new Map(images.map(image=>[image.id,image])),tiles=[],removed=new Set();
      const lines=((byID.size&&request.displayText)||request.detail||"").split("\\n");
      lines.forEach((line,index)=>{
        const match=line.match(/^ {0,3}!\\[[^\\]]*\\]\\(cantrip-preview:\\/\\/image\\/([^)\\s]+)\\)\\s*$/),image=match&&byID.get(match[1]);if(!image)return;removed.add(index);
        let above=index-1;while(above>=0&&!lines[above].trim())above--;let caption=(image.altText||"").trim();
        const label=above>=0&&!removed.has(above)&&lines[above].match(/^ {0,3}(?:#{1,6}[ \\t]+(.+?)[ \\t]*#*|\\*\\*([^*]+)\\*\\*|__([^_]+)__)[ \\t]*\\r?$/);
        if(label){const text=(label[1]||label[2]||label[3]).trim().replace(/:$/,"");if(text){removed.add(above);caption=text}}
        if(!tiles.some(tile=>tile.image===image))tiles.push({image,caption:caption||"Image"})});
      const text=lines.filter((line,index)=>!removed.has(index)).join("\\n").trim();
      if(text){const detail=document.createElement("div");detail.className="input-detail";inlineImages=byID.size?{sessionID,images:byID}:null;
        try{appendProse(detail,text)}finally{inlineImages=null}card.append(detail)}
      if(!tiles.length)return;const row=document.createElement("div");row.className="input-images";row.setAttribute("role","group");
      row.setAttribute("aria-label",tiles.length===1?"Image":`${tiles.length} images`);
      for(const {image,caption} of tiles){const figure=document.createElement("figure"),label=document.createElement("figcaption");figure.className="input-image";
        label.textContent=caption;figure.append(macImage(sessionID,image,"preview",caption),label);row.append(figure)}card.append(row)}
    function appendChatInputs(parent,session){
      const requests=session.pendingInputs||[],questions=requests.filter(r=>r.kind==="question");
      const previous=chatInputReply?.sessionID===session.id&&chatInputReply.token===token?chatInputReply:null;
      const chosen=previous?questions.find(r=>r.id===previous.id):null;
      const question=chosen||questions[0];chatInputReply=question?{id:question.id,sessionID:session.id,token}:null;
      $("draft").placeholder=question?`Reply in chat: ${question.title} (not passwords)`:"Message Cantrip...";
      if(previous&&$("draft").value.trim()){
        chatInputReply=previous;
        if(!chosen)$("draft").placeholder="Previous question is no longer waiting. Choose another question or delivery mode.";
      }
      for(const request of requests)parent.append(chatInputCard(session.id,request))
    }
    let desktopState=null;
    const desktopBytes=value=>Uint8Array.from(atob(value),c=>c.charCodeAt(0));
    function desktopBase64(bytes){let result="";for(let i=0;i<bytes.length;i+=8192)result+=String.fromCharCode(...bytes.subarray(i,i+8192));return btoa(result)}
    let mcpState=null,mcpTab=null,mcpTimer=null;
    let policyState=null,policySaving=false,privacyTasks=null,privacyTest=null,privacyFocus=null;
    $("tabPolicy").onclick=()=>{if(tabSaving||movingTab)return;$("tabEditor").close();editingTab=null;$("policyError").textContent="";$("policyEditor").showModal();loadPolicy()};
    $("policyDone").onclick=()=>$("policyEditor").close();$("policyReload").onclick=()=>{privacyTasks=null;loadPolicy()};$("policyEditor").addEventListener("close",()=>{policyState=null;privacyTasks=null;privacyTest=null;privacyFocus=null});
    async function loadPolicy(){try{policyState=await api("/api/v1/policy");$("policyError").textContent=policyState.loadError||"";$("privacyGateError").textContent=""}catch(e){policyState=null;$("policyError").textContent=e.message||"The agent policy isn't available on this Mac."}renderPolicy()}
    // A failed change reloads the policy, then shows why (in errorBox) so the reload doesn't clear it.
    async function policyPost(body,errorBox="policyError"){if(!policyState||policySaving)return false;policySaving=true;
      try{policyState=await api("/api/v1/policy",{method:"POST",body:JSON.stringify({...body,revision:policyState.policy.revision})});$("policyError").textContent="";$("privacyGateError").textContent="";return true}
      catch(e){const message=e.message||"That didn't save.";await loadPolicy();$(errorBox).textContent=message;return false}finally{policySaving=false;renderPolicy()}}
    function policyLines(id){return $(id).value.split("\\n").map(s=>s.trim()).filter(Boolean)}
    function renderPolicy(){const data=policyState,list=$("policyRules");list.replaceChildren();renderPrivacyGate(data);if(!data)return;const p=data.policy;
      $("policyEnabled").checked=p.enabled;$("policyEnabled").disabled=policySaving;$("policyFile").textContent=`Saved in ${data.file} · revision ${p.revision}`;
      for(const effect of ["deny","ask","allow"]){const rules=(p.rules||[]).filter(r=>r.effect===effect);if(!rules.length)continue;
        list.append(el("h3","",{deny:"Always blocked",ask:"Needs approval",allow:"Always allowed"}[effect]+` (${rules.length})`));
        for(const r of rules){const row=el("div",`policy-rule${r.enabled===false?" off":""}`),head=el("div","policy-head");
          head.append(el("strong","",r.id),el("span",`policy-effect ${effect}`,{deny:"Deny",ask:"Ask",allow:"Allow"}[effect]));
          const on=el("label"),box=document.createElement("input");box.type="checkbox";box.checked=r.enabled!==false;box.disabled=policySaving;
          box.onchange=()=>policyPost({setRuleEnabled:{id:r.id,enabled:box.checked}});on.append(box," On");head.append(on);
          const remove=el("button","control","Remove");remove.type="button";remove.disabled=policySaving;remove.onclick=()=>{if(confirm(`Remove the rule ${r.id}?`))policyPost({removeRule:r.id})};head.append(remove);
          row.append(head,el("span","",r.reason),el("span","muted",data.summaries?.[r.id]||""));if(r.source&&r.source!=="default"&&r.source!=="user")row.append(el("span","muted",`From ${r.source}`));list.append(row)}}
      if((p.projects||[]).length){list.append(el("h3","","Project overrides"));for(const project of p.projects){const row=el("div","policy-rule");row.append(el("strong","",project.path));
        if((project.disabled||[]).length)row.append(el("span","muted",`Turned off here: ${project.disabled.join(", ")}`));
        for(const r of project.rules||[])row.append(el("span","",`${r.effect}: ${r.id} — ${data.summaries?.[r.id]||""}`));list.append(row)}}
      const conflicts=$("policyConflicts");conflicts.replaceChildren();$("policyConflictsTitle").textContent=`Imported rules a stricter rule overrides (${(p.conflicts||[]).length})`;
      for(const c of p.conflicts||[]){const row=el("div","policy-rule");row.append(el("strong","",`${c.imported} → ${c.stricter}`),el("span","",c.note),el("span","muted",c.source));conflicts.append(row)}
      if(!(p.conflicts||[]).length)conflicts.append(el("p","muted","None."));
      const imports=$("policyImports");imports.replaceChildren();for(const i of p.imports||[]){const row=el("div","policy-rule");
        row.append(el("strong","",`${i.source}: ${i.rules} rule(s) from ${i.file}`),el("span","muted",i.backup?`Backup: ${i.backup}`:"Nothing to back up"));imports.append(row)}
      if(!(p.imports||[]).length)imports.append(el("p","muted","Nothing imported yet."));
      if(document.activeElement!==$("policyJSON"))$("policyJSON").value=JSON.stringify({enabled:p.enabled,rules:p.rules,projects:p.projects,privateTerms:p.privateTerms,privacyGate:p.privacyGate},null,2);
      $("policyAddSave").disabled=policySaving;$("policyJSONSave").disabled=policySaving}
    $("policyEnabled").onchange=()=>policyPost({enabled:$("policyEnabled").checked});
    $("policyAdd").onsubmit=async event=>{event.preventDefault();const rule={id:$("policyAddID").value.trim(),effect:$("policyAddEffect").value,reason:$("policyAddReason").value.trim()};
      for(const[key,id]of[["commands","policyAddCommands"],["paths","policyAddPaths"],["mcp","policyAddMCP"],["hours","policyAddHours"],["repos","policyAddRepos"]]){const v=policyLines(id);if(v.length)rule[key]=v}
      if(await policyPost({rule})){for(const id of["policyAddID","policyAddReason","policyAddCommands","policyAddPaths","policyAddMCP","policyAddHours","policyAddRepos"])$(id).value="";$("policyAddBox").open=false}};
    $("policyJSONSave").onclick=()=>{let policy;try{policy=JSON.parse($("policyJSON").value)}catch(e){$("policyError").textContent=`That isn't valid JSON: ${e.message}`;return}policyPost({policy})};
    // Privacy Gate: where each Home chat message and scheduled Home task runs. Hidden for a Mac without it.
    const privacyRouteChoices=[["auto","Decide each time"],["local","Always local"],["cloud","Always cloud, without private tools"],["cloudWithPrivateTools","Always cloud, with private tools"]];
    const privacyRouteNames={local:"Local",cloud:"Cloud",redactApprove:"Ask first",offline:"Offline"};
    const privacyDetectorNames={secret:"secrets",ssn:"Social Security numbers",card:"card numbers",account:"account numbers",email:"email addresses",phone:"phone numbers",address:"street addresses",name:"people's names"};
    const privacyGlyphPaths={local:'<path d="M2.5 7.6 8 3l5.5 4.6M4 6.5V13h8V6.5M6.6 13V9.8h2.8V13"/>',cloud:'<path d="M5 12.5h6.5a2.5 2.5 0 0 0 .2-5A3.6 3.6 0 0 0 4.8 8 2.25 2.25 0 0 0 5 12.5z"/>',
      redactApprove:'<path d="M2 8c1.5-2.7 3.6-4 6-4s4.5 1.3 6 4c-1.5 2.7-3.6 4-6 4s-4.5-1.3-6-4z"/><circle cx="8" cy="8" r="1.7"/><path d="M3 3l10 10"/>',offline:'<circle cx="8" cy="8" r="5.5" stroke-dasharray="2 2.2"/><path d="M4.5 11.5l7-7"/>'};
    function privacyGlyph(route){const svg=document.createElementNS("http://www.w3.org/2000/svg","svg");svg.setAttribute("viewBox","0 0 16 16");svg.setAttribute("aria-hidden","true");svg.setAttribute("class","privacy-glyph");svg.innerHTML=privacyGlyphPaths[route]||'<circle cx="8" cy="8" r="5.5"/>';return svg}
    // The route badge under a prompt. A slot is an invisible one that holds the line until the decision arrives.
    function privacyBadge(privacy,slot=false){const route=privacyRouteNames[privacy.route]?privacy.route:"",label=privacy.label||privacyRouteNames[route]||"Privacy check",badge=document.createElement("span"),text=document.createElement("span");
      badge.className=`privacy-badge ${privacy.mode==="enforce"?"enforce":"observe"}${route?` route-${route}`:""}${slot?" privacy-slot":""}`;text.className="privacy-label";text.textContent=label;badge.append(privacyGlyph(route),text);
      if(slot)badge.setAttribute("aria-hidden","true");else{badge.title=privacy.detail||label;badge.setAttribute("role","note");badge.setAttribute("aria-label",`Privacy Gate: ${label}${privacy.detail?`. ${privacy.detail}`:""}`)}return badge}
    // Once a conversation has badges, the latest prompt without one is still being checked.
    function privacyPendingID(messages){if(!messages.some(m=>m.privacy))return null;const last=messages.findLast(m=>m.role==="user");return last&&!last.privacy?last.id:null}
    function privacyRouteSelect(select,value){if(!select.options.length)for(const[route,label]of privacyRouteChoices)select.append(new Option(label,route));select.value=privacyRouteChoices.some(([route])=>route===value)?value:"auto";select.disabled=policySaving;return select}
    function privacyTaskRoute(gate,id){const tasks=gate.tasks||{};return tasks[id]??tasks[String(id).toUpperCase()]??tasks[String(id).toLowerCase()]??"auto"}
    function privacyRuleSummary(rule){const parts=[];if((rule.detectors||[]).length)parts.push(`Finds ${rule.detectors.map(d=>privacyDetectorNames[d]||d).join(", ")}`);
      if((rule.sources||[]).length)parts.push(`Names ${rule.sources.join(", ")}`);if(rule.privateTerms)parts.push("Finds your private terms");if(rule.repoWorkdir)parts.push("Work in a git repository");
      if((rule.scope||[]).length)parts.push(`Looks at: ${rule.scope.join(", ")}`);return parts.join(" · ")}
    function privacyClassifierText(gate,status){if(gate.classifier?.enabled===false)return `The classifier is off. Requests no rule covers take the default route (${privacyRouteNames[gate.defaultRoute]||gate.defaultRoute||"Cloud"}).`;
      if(!status)return "";if(status.from==="none"||!status.address)return `No classifier: ${status.problem||"Cantrip couldn't find one."}`;
      return `${status.model||"The server's model"} at ${status.address}${status.from==="privateLocal"?", from Private Local":""}`}
    function privacyTestText(result){if(!result.ok)return `Didn't work: ${result.error||"the classifier didn't answer."}`;const cloud=result.probabilities?.cloud;
      return `Answered in ${result.latencyMs??"?"} ms: ${privacyRouteNames[result.route]||result.route||"no route"}${typeof cloud==="number"?` · cloud probability ${Math.round(cloud*100)}%`:""}`}
    async function loadPrivacyTasks(){const state=privacyTasks={loaded:false,tasks:[],error:""};
      try{const data=await api("/api/v1/home/tasks");if(state!==privacyTasks)return;state.tasks=(data.tasks||[]).filter(task=>task?.id).map(task=>({id:task.id,title:task.title||"Untitled task"}))}
      catch(e){if(state!==privacyTasks)return;state.error=e.message||"they didn't load."}
      state.loaded=true;if($("policyEditor").open)renderPrivacyGate(policyState)}
    async function testPrivacyClassifier(){if(privacyTest?.busy||!policyState)return;const state=privacyTest={busy:true,text:"Asking the classifier…",failed:false};renderPrivacyGate(policyState);
      try{const result=await api("/api/v1/policy/privacy-test",{method:"POST"});if(state!==privacyTest)return;privacyTest={text:privacyTestText(result),failed:!result.ok}}
      catch(e){if(state!==privacyTest)return;privacyTest={text:`Didn't work: ${e.message||"the test didn't run."}`,failed:true}}
      privacyFocus="test";renderPrivacyGate(policyState)}
    // Changes copy the section that was read and change one field; errors show in the section.
    function privacyGatePost(change,key){const gate=policyState?.policy?.privacyGate;if(!gate)return;privacyFocus=key;if(policySaving){renderPrivacyGate(policyState);return}policyPost({privacyGate:{...gate,...change}},"privacyGateError")}
    function privacyRoutePost(task,route,key){privacyFocus=key;if(policySaving){renderPrivacyGate(policyState);return}policyPost({privacyRoute:{task,route}},"privacyGateError")}
    // Re-rendering replaces task pickers and rule switches: put focus back on the control that was changed.
    function privacyRestoreFocus(){const key=privacyFocus,active=document.activeElement;if(!key||policySaving||!$("policyEditor").open)return;privacyFocus=null;
      if(active&&active!==document.body&&active.isConnected&&!active.disabled)return;
      [...$("privacyGate").querySelectorAll("[data-focus-key]")].find(node=>node.dataset.focusKey===key)?.focus()}
    function renderPrivacyGate(data){const gate=data?.policy?.privacyGate;$("privacyGate").classList.toggle("hidden",!gate);if(!gate)return;if(!privacyTasks)loadPrivacyTasks();
      const status=data.privacyClassifier,busy=Boolean(privacyTest?.busy);
      $("privacyGateEnabled").checked=gate.enabled!==false;$("privacyMode").value=gate.mode==="enforce"?"enforce":"observe";$("privacyGateEnabled").disabled=policySaving;$("privacyMode").disabled=policySaving;
      $("privacyClassifier").textContent=privacyClassifierText(gate,status);$("privacyLog").textContent=status?.log?`Each decision is logged in ${status.log} on the Mac.`:"";
      $("privacyTest").disabled=busy;$("privacyTest").textContent=busy?"Testing…":"Test connection";$("privacyTestResult").textContent=privacyTest?.text||"";$("privacyTestResult").classList.toggle("failed",Boolean(privacyTest?.failed));
      privacyRouteSelect($("privacyChatRoute"),gate.chat);
      const tasks=$("privacyTasks");tasks.replaceChildren();
      if(!privacyTasks.loaded)tasks.append(el("p","muted","Loading Home's tasks…"));
      else{const rows=[...privacyTasks.tasks],known=new Set(rows.map(task=>String(task.id).toUpperCase()));
        for(const id of Object.keys(gate.tasks||{}))if(!known.has(id.toUpperCase()))rows.push({id,title:privacyTasks.error?`Task ${id.slice(0,8)}`:"A task that no longer exists"});
        if(privacyTasks.error)tasks.append(el("p","muted",`Home's tasks aren't available: ${privacyTasks.error}`));else if(!rows.length)tasks.append(el("p","muted","No Home tasks yet. Each task you schedule gets its own route here."));
        for(const task of rows){const row=el("div","privacy-route"),label=el("label","",task.title),select=document.createElement("select"),key=`task:${task.id}`;select.id=`privacyTask-${task.id}`;label.htmlFor=select.id;select.dataset.focusKey=key;
          privacyRouteSelect(select,privacyTaskRoute(gate,task.id));select.onchange=()=>privacyRoutePost(task.id,select.value,key);row.append(label,select);tasks.append(row)}}
      const rules=$("privacyRules");rules.replaceChildren();
      for(const rule of gate.rules||[]){const row=el("div",`policy-rule${rule.enabled===false?" off":""}`),head=el("div","policy-head"),chip=el("span",`policy-effect privacy-route route-${rule.askClassifier?"classifier":rule.route}`),on=el("label"),box=document.createElement("input"),key=`rule:${rule.id}`,summary=privacyRuleSummary(rule);
        chip.append(privacyGlyph(rule.askClassifier?"":rule.route),rule.askClassifier?"Classifier decides":privacyRouteNames[rule.route]||rule.route);box.type="checkbox";box.checked=rule.enabled!==false;box.disabled=policySaving;box.dataset.focusKey=key;box.setAttribute("aria-label",`${rule.id} on`);
        box.onchange=()=>privacyGatePost({rules:(gate.rules||[]).map(r=>r.id===rule.id?{...r,enabled:box.checked}:r)},key);on.append(box," On");head.append(el("strong","",rule.id),chip,on);row.append(head);if(summary)row.append(el("span","muted",summary));rules.append(row)}
      if(!(gate.rules||[]).length)rules.append(el("p","muted","No rules: the classifier decides every request."));
      privacyRestoreFocus()}
    $("privacyGateEnabled").onchange=()=>privacyGatePost({enabled:$("privacyGateEnabled").checked},"enabled");
    $("privacyMode").onchange=()=>privacyGatePost({mode:$("privacyMode").value},"mode");
    $("privacyChatRoute").onchange=()=>privacyRoutePost(null,$("privacyChatRoute").value,"chat");
    $("privacyTest").onclick=()=>testPrivacyClassifier();
    function el(tag,cls="",text){const n=document.createElement(tag);if(cls)n.className=cls;if(text!==undefined)n.textContent=text;return n}
    __CONNECTOR_SCRIPT__
    function mcpStatus(s){if(!s.enabled)return["Off",""];const p=s.state?.phase;if(!s.oauth)return[s.credentials?"Credentials in keychain":"Ready",""];
      return({ready:[s.state?.expiresAt?`Signed in · token until ${new Date(s.state.expiresAt).toLocaleTimeString([], {hour:"numeric",minute:"2-digit"})}`:"Signed in",""],connecting:["Signing in…",""],awaitingApproval:["Waiting for your OK","attn"],needsLogin:["Log in to finish","attn"],locked:["Keychain locked","warn"],failed:["Sign-in failed","warn"]})[p]||["Not signed in","warn"]}
    function renderConnected(servers){const list=$("mcpList");list.replaceChildren();const backends=["Copilot","Claude Code","Codex","Antigravity"];const tabOff=new Set(mcpState?.tabDisabled||[]);
      if(!servers.length){list.append(el("p","muted","No matching accounts. Try Discover to connect an app."));return}
      for(const s of servers){const row=el("div","mcp-row"),head=el("div","mcp-head");head.append(el("strong","",s.connector?`${s.connector.listing.title} · ${s.connector.account}`:s.name),el("span","muted",s.connector?(s.connector.readOnly?"Read only":"Ask before changes"):s.remote?"Remote":"Local"));
        const[st,cls]=mcpStatus(s);head.append(el("span",`mcp-status ${cls}`,st));const phase=s.state?.phase;
        const button=(label,action,primary)=>{const b=el("button",`control${primary?" primary":""}`,label);b.type="button";b.onclick=()=>mcpAction({action,name:s.name});return b};
        if(s.oauth&&s.enabled){if(["connecting","awaitingApproval","needsLogin"].includes(phase))head.append(button("Cancel","cancel"));else if(phase==="ready")head.append(button("Sign Out","signOut"));else head.append(button(phase==="failed"?"Retry":"Connect","connect",true))}
        row.append(head);
        if(s.connector){head.append(connectorButton("Access",()=>reviewConnector(s.connector.listing,s)),connectorButton("Disconnect",()=>{if(confirm("Remove this account from all tabs and agents?"))mcpAction({action:"disconnectConnector",name:s.name})}))}
        const sw=el("div","mcp-switches");const check=(label,on,body)=>{const l=el("label");const c=document.createElement("input");c.type="checkbox";c.checked=on;c.onchange=()=>mcpAction({...body,name:s.name,enabled:c.checked});l.append(c," "+label);return l};
        sw.append(check("On",s.enabled,{action:"setEnabled"}));for(const b of backends)sw.append(check(b,!(s.disabledBackends||[]).includes(b),{action:"setBackend",backend:b}));if(mcpTab)sw.append(check("This tab",!tabOff.has(s.name),{action:"setTab",tab:mcpTab}));row.append(sw);
        if(s.enabled){const rsw=el("fieldset","mcp-scope mcp-switches");rsw.setAttribute("aria-label",`Use ${s.name} in`);rsw.append(el("legend","","Use in:"));for(const[rid,rl]of[["home","Home"],["agents","Agents"],["tabs","Project Tabs"]])rsw.append(check(rl,!(s.disabledRoles||[]).includes(rid),{action:"setRole",role:rid}));row.append(rsw)}
        if(s.state&&["awaitingApproval","needsLogin","connecting","failed","locked"].includes(phase)){const page=el("div","mcp-page");if(s.state.message)page.append(el("p","muted",s.state.message));
          if(s.state.screenshot){const img=document.createElement("img");img.alt=`The sign-in page for ${s.name}`;img.src=`data:image/jpeg;base64,${s.state.screenshot}`;page.append(img)}
          if(phase==="awaitingApproval"){const a=el("div","tab-actions");a.append(button("Decline","decline"),button("Approve","approve",true));page.append(a)}row.append(page)}
        list.append(row)}}
    let backendsState=null,backendsTimer=null,backendsShown="";
    $("tabBackends").onclick=()=>{if(tabSaving||movingTab)return;$("tabEditor").close();editingTab=null;$("backendsError").textContent="";$("backendsStatus").textContent="";$("backendsEditor").showModal();loadBackends()};
    $("backendsDone").onclick=()=>$("backendsEditor").close();$("backendsEditor").addEventListener("close",()=>{clearTimeout(backendsTimer);backendsState=null;backendsShown="";$("backendsList").replaceChildren()});
    $("backendsCheck").onclick=()=>backendsAction({action:"check"});
    async function loadBackends(){clearTimeout(backendsTimer);if(!$("backendsEditor").open)return;try{backendsState=await api("/api/v1/backends");$("backendsError").textContent="";renderBackends()}catch(e){$("backendsError").textContent=e.status===404?"Update Cantrip on the Mac to see backend status.":(e.message||"Backend status isn't available.")}
      const busy=(backendsState?.backends||[]).some(b=>b.checking||backendPending(b)||b.update?.state==="updating");backendsTimer=setTimeout(loadBackends,busy?1500:8000)}
    async function backendsAction(body){try{backendsState=await api("/api/v1/backends",{method:"POST",body:JSON.stringify(body)});$("backendsError").textContent="";$("backendsStatus").textContent=body.action==="check"?"Checking…":body.action==="update"?(backendsState.message||""):"";renderBackends();clearTimeout(backendsTimer);backendsTimer=setTimeout(loadBackends,800)}catch(e){$("backendsError").textContent=e.message||"That didn't work."}}
    const backendStates={ready:["Ready",""],signedOut:["Signed out","warn"],outOfQuota:["Out of quota","warn"],notInstalled:["Not installed",""],unknown:["Unknown","attn"]};
    function backendTime(iso){const d=iso?new Date(iso):null;return d&&!isNaN(d)?d.toLocaleString([],{month:"short",day:"numeric",hour:"numeric",minute:"2-digit"}):""}
    function backendPending(b){return !!(b.signIn?.code||b.signIn?.codeEntry)}
    // A poll that changed nothing leaves the rows alone, and one that did keeps a code being pasted and its focus.
    function renderBackends(){const list=$("backendsList"),shown=JSON.stringify(backendsState?.backends||[]);if(shown===backendsShown&&list.childElementCount)return;backendsShown=shown;
      const typed={};for(const i of list.querySelectorAll("input[data-backend]"))typed[i.dataset.backend]={value:i.value,focused:document.activeElement===i};list.replaceChildren();
      for(const b of backendsState?.backends||[]){const row=el("div","mcp-row"),head=el("div","mcp-head"),[label,cls]=backendStates[b.state]||backendStates.unknown;
        row.setAttribute("role","group");row.setAttribute("aria-label",`${b.name}: ${label}`);
        head.append(el("strong","",b.name),el("span",`mcp-status ${cls}`,b.checking?"Checking…":label));
        const button=(text,action,aria,primary,more)=>{const x=el("button",`control${primary?" primary":""}`,text);x.type="button";x.setAttribute("aria-label",aria);x.onclick=()=>backendsAction({action,id:b.id,...more});return x};
        head.append(button("Check now","check",`Check ${b.name} now`));if(b.update?.canUpdate)head.append(button("Update now","update",`Update ${b.name} now`));
        const pending=backendPending(b);if(pending)head.append(button("Cancel","cancelSignIn",`Cancel the ${b.name} sign-in`));
        else if(b.state!=="notInstalled"&&(b.state==="signedOut"||b.signedIn!==true)){head.append(button("Sign in","signIn",`Sign in to ${b.name}`,true,b.signIn?.mode==="pasteCode"?{method:"code"}:{}));if(b.signIn?.offersTerminal)head.append(button("Use Terminal on Mac","signIn",`Use Terminal on Mac, ${b.name} sign-in`,false,{method:"terminal"}))}
        row.append(head);const lines=el("div","backend-lines");const line=(text,c="muted")=>{if(text)lines.append(el("span",c,text))};
        line(b.summary,"");if(b.state==="notInstalled")line(`Install ${b.name} on the Mac to use it.`);
        if(b.path)line(`Installed: ${b.path}${b.version?` · ${b.version}`:""}`);if(b.account||b.authMethod||b.plan)line(`Account: ${[b.account,b.authMethod,b.plan].filter(Boolean).join(" · ")}`);
        for(const q of b.quota||[])line(`${q.name}: ${q.usedPercent==null?"usage unknown":`${Math.round(q.usedPercent)}% used`}${q.resetsAt?` · resets ${backendTime(q.resetsAt)}`:""}`);
        if(b.lastSuccessAt)line(`Last successful run: ${backendTime(b.lastSuccessAt)}`);if(b.lastAuthError)line(`Last sign-in error: ${b.lastAuthError.message} (${backendTime(b.lastAuthError.at)})`,"mcp-warn");
        if(b.problem&&b.state==="unknown")line(b.problem,"mcp-warn");const u=b.update;
        if(u?.state==="updating")line("Updating the CLI now…");else if(u?.state==="waiting")line(u.message);else if(u?.message)line(`Last update: ${u.message}${u.at?` (${backendTime(u.at)})`:""}`,u.outcome==="rolledBack"||u.outcome==="failed"?"mcp-warn":"muted");else if(u&&!u.auto)line("Automatic updates are off");line(b.checking?"Checking now…":b.checkedAt?`Checked ${backendTime(b.checkedAt)}`:"Not checked yet");row.append(lines);
        const s=b.signIn||{};if(s.codeEntry){const page=el("div","mcp-page"),note=el("p","muted",s.message||"Open the link on any device and sign in. Copy the code on that page and paste it here.");note.setAttribute("role","status");page.append(note);
          if(s.url){const acts=el("div","tab-actions"),a=el("a","control primary backend-link","Open link");a.href=s.url;a.target="_blank";a.rel="noopener noreferrer";a.setAttribute("aria-label",`Open link, ${b.name} sign-in`);
            const copy=el("button","control","Copy link");copy.type="button";copy.setAttribute("aria-label",`Copy link, ${b.name} sign-in`);copy.onclick=()=>navigator.clipboard?.writeText(s.url).then(()=>{$("backendsStatus").textContent="Link copied."});acts.append(a,copy);page.append(acts)}
          if(s.codeEntry==="waiting"){const form=el("form","backend-paste"),i=document.createElement("input"),send=el("button","control","Submit code");send.setAttribute("aria-label",`Submit code, ${b.name} sign-in`);i.type="text";i.placeholder="Paste the code";i.autocomplete="off";i.spellcheck=false;i.autocapitalize="off";i.dataset.backend=b.id;i.setAttribute("aria-label",`${b.name} sign-in code`);send.type="submit";
            i.value=typed[b.id]?.value||"";send.disabled=!i.value.trim();i.oninput=()=>{send.disabled=!i.value.trim()};form.onsubmit=e=>{e.preventDefault();const code=i.value;if(!code.trim())return;i.value="";send.disabled=true;backendsAction({action:"submitSignInCode",id:b.id,code})};
            form.append(i,send);page.append(form);if(typed[b.id]?.focused)queueMicrotask(()=>i.focus())}row.append(page)}
        else if(pending){const page=el("div","mcp-page");page.append(el("p","muted",s.message||"Open the link on any device and enter the code."),el("div","backend-code",s.code));
          const acts=el("div","tab-actions");if(s.url){const a=el("a","control primary backend-link","Open link");a.href=s.url;a.target="_blank";a.rel="noopener";a.setAttribute("aria-label",`Open the ${b.name} sign-in page`);acts.append(a)}
          const copy=el("button","control","Copy code");copy.type="button";copy.setAttribute("aria-label",`Copy the ${b.name} sign-in code`);copy.onclick=()=>navigator.clipboard?.writeText(s.code).then(()=>{$("backendsStatus").textContent="Code copied."});acts.append(copy);page.append(acts);row.append(page)}
        else if(s.message)row.append(el("p","muted",s.message));else if(s.mode==="terminal"&&b.state!=="ready"&&b.state!=="notInstalled")row.append(el("p","muted",s.hint));
        list.append(row)}}
    let skillsState=null,skillsTimer=null,skillsSaving=false;
    $("tabSkills").onclick=()=>{if(tabSaving||movingTab)return;$("tabEditor").close();editingTab=null;$("skillsError").textContent="";$("skillsStatus").textContent="";$("skillsEditor").showModal();loadSkills()};
    $("skillsDone").onclick=()=>$("skillsEditor").close();$("skillsEditor").addEventListener("close",()=>{clearTimeout(skillsTimer);skillsState=null});
    $("skillsSync").onclick=()=>skillsAction({action:"sync"});
    async function loadSkills(){clearTimeout(skillsTimer);if(!$("skillsEditor").open)return;try{skillsState=await api("/api/v1/skills");$("skillsError").textContent="";renderSkills()}catch(e){$("skillsError").textContent=e.message||"This Mac's Cantrip doesn't share skills yet."}
      skillsTimer=setTimeout(loadSkills,skillsState?.checking?2000:10000)}
    async function skillsAction(body){if(skillsSaving)return;skillsSaving=true;try{skillsState=await api("/api/v1/skills",{method:"POST",body:JSON.stringify(body)});$("skillsError").textContent="";$("skillsStatus").textContent=(skillsState.messages||[]).join(" · ");renderSkills();clearTimeout(skillsTimer);skillsTimer=setTimeout(loadSkills,skillsState.checking?2000:10000)}catch(e){$("skillsError").textContent=`${e.message||"That didn't work."} Not retried.`}finally{skillsSaving=false}}
    function renderSkills(){const list=$("skillsList");list.replaceChildren();const st=skillsState||{};const warn=text=>el("p","mcp-warn","! "+text);
      const skills=st.skills||[];list.append(el("h3","",`Skills (${skills.length})`));
      if(!skills.length)list.append(el("p","muted","No skills in Cantrip's library yet. Add one on the Mac with cantrip skills add PATH."));
      for(const s of skills){const row=el("div","mcp-row"),head=el("div","mcp-head"),label=el("label"),c=document.createElement("input");c.type="checkbox";c.checked=s.enabled;
        const seen=(s.backends||[]).length?`Seen by ${s.backends.join(", ")}`:"No backend sees it";c.setAttribute("aria-label",`${s.name}, ${s.enabled?"on":"off"}. ${seen}`);
        c.onchange=()=>skillsAction({action:"setEnabled",name:s.name,enabled:c.checked});label.append(c," ",el("strong","",s.name));head.append(label,el("span","mcp-status"+((s.problems||[]).length?" warn":""),seen));row.append(head);
        if(s.description)row.append(el("p","muted",s.description));for(const p of s.problems||[])row.append(warn(p));list.append(row)}
      const rules=st.rules||[];list.append(el("h3","","Folder rules"));if(!rules.length)list.append(el("p","muted","No folder rules. Add some on the Mac with cantrip instructions edit FOLDER."));
      for(const r of rules)list.append(el("div","mcp-row",`${r.folder} — ${r.lines} line${r.lines===1?"":"s"}${r.mirror?` (mirrored to ${r.mirror})`:""}`));
      const bar=el("div","mcp-head");bar.append(el("h3","grow","Drift"));const check=el("button","control",st.checking?"Checking…":"Check now");check.type="button";check.disabled=Boolean(st.checking);check.onclick=()=>skillsAction({action:"check"});bar.append(check);list.append(bar);
      if(st.driftCheckedAt)list.append(el("p","muted",`Last checked ${new Date(st.driftCheckedAt).toLocaleTimeString([], {hour:"numeric",minute:"2-digit"})}`));
      const drift=st.drift||[];if(!drift.length&&st.driftCheckedAt&&!st.checking)list.append(el("p","muted","No drift found."));for(const d of drift){const row=el("div","mcp-row");row.append(el("strong","",d.path),warn(d.problem));list.append(row)}}
    let secretsTimer=null;
    $("tabSecrets").onclick=()=>{if(tabSaving||movingTab)return;$("tabEditor").close();editingTab=null;$("secretsError").textContent="";$("secretsEditor").showModal();loadSecrets()};
    $("secretsDone").onclick=()=>$("secretsEditor").close();$("secretsEditor").addEventListener("close",()=>clearTimeout(secretsTimer));
    $("secretsSync").onclick=async()=>{try{renderSecrets(await api("/api/v1/secrets",{method:"POST",body:JSON.stringify({action:"sync"})}));$("secretsError").textContent="";clearTimeout(secretsTimer);secretsTimer=setTimeout(loadSecrets,1500)}catch(e){$("secretsError").textContent=e.message||"That didn't work."}};
    async function loadSecrets(){clearTimeout(secretsTimer);if(!$("secretsEditor").open)return;let data=null;try{data=await api("/api/v1/secrets");$("secretsError").textContent="";renderSecrets(data)}catch(e){$("secretsError").textContent=e.message||"Secrets aren't available on this Mac."}
      secretsTimer=setTimeout(loadSecrets,data?.syncing?1500:15000)}
    function renderSecrets(data){const when=t=>t?new Date(t).toLocaleString([], {dateStyle:"medium",timeStyle:"short"}):"never";const items=data.items||[];
      $("secretsSync").disabled=Boolean(data.syncing)||data.available===false;$("secretsSync").textContent=data.syncing?"Waiting for the Mac…":"Unlock on the Mac & Sync";
      const parts=[`Bitwarden folder “${data.folder}” · ${items.length} secret${items.length===1?"":"s"} · last sync ${when(data.lastSync)}`];
      if(data.syncing)parts.push(`A password dialog is open on the Mac (asked from ${data.requestedBy||"here"}).`);else if(data.lastReport)parts.push(data.lastReport);
      if(data.available===false)parts.push("The Bitwarden CLI isn't installed on the Mac.");$("secretsStatus").textContent=parts.join(" ");
      if(data.lastError&&!data.syncing)$("secretsError").textContent=data.lastError;
      const list=$("secretsList");list.replaceChildren();for(const s of items){const row=el("div","secret-row");row.append(el("code","",s.name),el("span","muted",s.kind==="fields"?(s.fields||[]).join(" "):s.kind));list.append(row)}
      for(const skipped of data.skipped||[])list.append(el("p","muted",`Skipped ${skipped}`))}
    __SETTINGS_WEB_SCRIPT__
    function openDesktop(){desktopState={token,lease:null,frame:null,sequence:0,timer:null,saving:false,starting:false,generation:0};$("desktopError").textContent="";$("desktopEditor").showModal();loadDesktopStatus()}
    async function loadDesktopStatus(){const state=desktopState;if(!state)return;
      try{const data=await api("/api/v1/mac-access");if(desktopState!==state||token!==state.token)return;
        $("desktopStart").disabled=!data.desktopEnabled||Boolean(state.lease)||state.starting;
        $("desktopPermissions").replaceChildren();const title=document.createElement("strong");title.textContent=data.name;$("desktopPermissions").append(title);
        if(!data.desktopEnabled)$("desktopError").textContent="Enable View Mac in Cantrip settings on the Mac first. This cannot be enabled remotely.";
        for(const issue of data.issues){const notice=document.createElement("p");notice.textContent=issue.title;$("desktopPermissions").append(notice)}
        for(const permission of data.permissions){const row=document.createElement("div"),label=document.createElement("span"),button=document.createElement("button");
          label.textContent=`${permission.title}: ${permission.state==="granted"?"Granted":permission.state==="notGranted"?"Not granted":permission.state==="restartRequired"?"Reopen Cantrip on the Mac":permission.state==="needsAttention"?"Needs attention":"Check on Mac"} `;
          button.className="control";button.textContent="Open on Mac";button.onclick=async()=>{if(desktopState!==state||token!==state.token)return;button.disabled=true;
            try{await api("/api/v1/mac-access",{method:"POST",body:JSON.stringify({permission:permission.permission})})}
            catch(error){if(desktopState===state)$("desktopError").textContent=error.message}finally{button.disabled=false}};row.append(label,button);$("desktopPermissions").append(row)}}
      catch(error){if(desktopState===state)$("desktopError").textContent=`${error.message} Update and reopen Cantrip if Mac access is unavailable.`}}
    async function startDesktop(){const state=desktopState;if(!state||state.lease||state.starting||token!==state.token)return;
      if(!crypto?.subtle){$("desktopError").textContent="A secure browser context is required for encrypted viewing.";return}
      state.starting=true;const generation=++state.generation;$("desktopStart").disabled=true;
      try{const lease=await api("/api/v1/desktop/start",{method:"POST",body:JSON.stringify({control:$("desktopControl").checked})});
        if(desktopState!==state||token!==state.token||generation!==state.generation){if(token===state.token)await api("/api/v1/desktop/stop",{method:"POST",body:JSON.stringify({id:lease.id,token:lease.token})});return}
        state.lease=lease;state.key=await crypto.subtle.importKey("raw",desktopBytes(lease.key),"AES-GCM",false,["encrypt","decrypt"]);
        if(desktopState!==state||token!==state.token||generation!==state.generation)return;
        $("desktopDisplay").replaceChildren();for(const display of lease.displays){const option=document.createElement("option");option.value=display.id;option.textContent=display.name;$("desktopDisplay").append(option)}
        $("desktopLive").classList.remove("hidden");$("desktopImage").style.width=`${Number($("desktopZoom").value)*100}%`;$("desktopInput").classList.toggle("hidden",!lease.control);$("desktopError").textContent="";refreshDesktop()}
      catch(error){if(desktopState===state)$("desktopError").textContent=`${error.message} Not retried; the Mac may retain a lease for up to 60 seconds.`}
      finally{state.starting=false;if(desktopState===state)$("desktopStart").disabled=Boolean(state.lease)}}
    async function refreshDesktop(){const state=desktopState;if(!state?.lease||document.hidden)return;
      const lease=state.lease,displayID=Number($("desktopDisplay").value);if(state.timer)clearTimeout(state.timer);
      try{const frame=await api("/api/v1/desktop/frame",{method:"POST",body:JSON.stringify({id:lease.id,token:lease.token,displayID})});
        if(desktopState!==state||state.lease!==lease||token!==state.token)return;
        const encrypted=desktopBytes(frame.encryptedJPEG),ad=new TextEncoder().encode(`cantrip-desktop|${lease.id}|${frame.id}|${frame.display.id}|${frame.width}|${frame.height}`);
        const plain=await crypto.subtle.decrypt({name:"AES-GCM",iv:encrypted.slice(0,12),additionalData:ad},state.key,encrypted.slice(12));
        if(desktopState!==state||state.lease!==lease||token!==state.token)return;
        if(Number($("desktopDisplay").value)===displayID){state.frame=frame;$("desktopImage").src=`data:image/jpeg;base64,${desktopBase64(new Uint8Array(plain))}`}}
      catch(error){if(desktopState===state){$("desktopError").textContent=`${error.message} Viewing stopped. Start a new session to reconnect.`;endDesktop(false);return}}
      if(desktopState===state)state.timer=setTimeout(refreshDesktop,1000)}
    async function desktopInput(command){const state=desktopState;if(!state?.lease?.control||!state.frame||state.saving||token!==state.token)return;
      state.saving=true;const lease=state.lease,sequence=++state.sequence;command.frameID=state.frame.id;
      try{const iv=crypto.getRandomValues(new Uint8Array(12)),ad=new TextEncoder().encode(`cantrip-desktop|${lease.id}|input|${sequence}`);
        const cipher=new Uint8Array(await crypto.subtle.encrypt({name:"AES-GCM",iv,additionalData:ad},state.key,new TextEncoder().encode(JSON.stringify(command))));
        const combined=new Uint8Array(iv.length+cipher.length);combined.set(iv);combined.set(cipher,iv.length);
        if(desktopState!==state||token!==state.token||state.lease!==lease)return;
        await api("/api/v1/desktop/input",{method:"POST",body:JSON.stringify({id:lease.id,token:lease.token,sequence,encrypted:desktopBase64(combined)})});
        if(desktopState===state)$("desktopError").textContent="Input sent. Verify the screen; this is not confirmation of macOS authorization."}
      catch(error){if(desktopState===state)$("desktopError").textContent=`${error.message} Input was not retried.`}
      finally{delete command.text;state.saving=false}}
    async function endDesktop(close=true){const state=desktopState;if(!state)return;const lease=state.lease;state.generation++;state.lease=null;state.frame=null;state.key=null;
      if(state.timer)clearTimeout(state.timer);$("desktopImage").removeAttribute("src");$("desktopText").value="";$("desktopLive").classList.add("hidden");$("desktopStart").disabled=false;
      if(close){desktopState=null;$("desktopEditor").close()}
      if(lease&&token===state.token){try{await api("/api/v1/desktop/stop",{method:"POST",body:JSON.stringify({id:lease.id,token:lease.token})})}
        catch(error){$("actionError").textContent="View cleared; the Mac's session may remain until its 60-second idle timeout."}}}
    $("browserViewerClose").onclick=()=>$("browserViewer").close();$("browserViewer").addEventListener("close",()=>{clearTimeout(browserViewerTimer);$("browserViewerImage").removeAttribute("src")});
    $("desktopStart").onclick=startDesktop;$("desktopEnd").onclick=()=>endDesktop(false);$("desktopDone").onclick=()=>endDesktop();$("desktopReload").onclick=loadDesktopStatus;
    $("desktopEditor").addEventListener("cancel",()=>endDesktop());$("desktopZoom").onchange=()=>{$("desktopImage").style.width=`${Number($("desktopZoom").value)*100}%`};
    $("desktopDisplay").onchange=()=>{if(desktopState)desktopState.frame=null;$("desktopImage").removeAttribute("src");$("desktopText").value=""};
    $("desktopImage").onclick=event=>{const rect=event.currentTarget.getBoundingClientRect();if(rect.width&&rect.height)desktopInput({kind:$("desktopClick").value,x:(event.clientX-rect.left)/rect.width,y:(event.clientY-rect.top)/rect.height})};
    $("desktopImage").onkeydown=event=>{if(event.key==="Enter"){event.preventDefault();desktopInput({kind:"click",x:0.5,y:0.5})}};
    $("desktopSend").onclick=()=>{const text=$("desktopText").value;$("desktopText").value="";if(text)desktopInput({kind:"text",text})};
    for(const [id,key] of [["desktopReturn","return"],["desktopTab","tab"],["desktopEscape","escape"],["desktopDelete","delete"]])$(id).onclick=()=>desktopInput({kind:"key",key});
    $("desktopUp").onclick=()=>desktopInput({kind:"scroll",delta:3});$("desktopDown").onclick=()=>desktopInput({kind:"scroll",delta:-3});
    document.addEventListener("visibilitychange",()=>{if(document.hidden&&desktopState)endDesktop()});
    addEventListener("pagehide",()=>{if(desktopState)endDesktop()});
    function safeURL(raw,image=false){try{const url=new URL(raw,location.href);if(url.protocol==="https:"||url.protocol==="http:"||(!image&&url.protocol==="mailto:"))return url.href}catch{}return null}
    function appendInline(parent,source){source=source.replace(/<br\\s*\\/?\\s*>/gi,"\\n");let cursor=0,plain="";
      const flush=()=>{if(plain){parent.append(document.createTextNode(plain));plain=""}};
      const paired=(marker,tag)=>{const end=source.indexOf(marker,cursor+marker.length);if(end<0)return false;flush();const node=document.createElement(tag);appendInline(node,source.slice(cursor+marker.length,end));parent.append(node);cursor=end+marker.length;return true};
      while(cursor<source.length){if(source[cursor]==="\\\\"&&cursor+1<source.length){plain+=source[cursor+1];cursor+=2;continue}
        if(source[cursor]==="`"){const end=source.indexOf("`",cursor+1);if(end>=0){flush();const code=document.createElement("code");code.textContent=source.slice(cursor+1,end);parent.append(code);cursor=end+1;continue}}
        if(source[cursor]==="@"&&source[cursor+1]==="["){const mention=source.slice(cursor).match(/^@\\[([^\\[\\]\\n]{1,120})\\]\\(cantrip-tab:([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\\)/);if(mention){flush();parent.append(mentionNode(mention[1],mention[2]));cursor+=mention[0].length;continue}}
        const image=source.slice(cursor).match(/^!\\[([^\\]]*)\\]\\(([^)\\s]+)(?:\\s+["'][^"']*["'])?\\)/);
        if(image){const preview=inlineImages&&image[2].startsWith("cantrip-preview://image/")?inlineImages.images.get(image[2].slice(24)):null,web=/^https?:\\/\\//i.test(image[2]),imageURL=web&&!textOnlyImages&&safeURL(image[2],true);flush();
          if(preview)parent.append(macImage(inlineImages.sessionID,preview,"preview",image[1]||preview.altText||"Generated image"));
          else if(imageURL){const img=document.createElement("img");img.alt=image[1];img.src=imageURL;img.loading="lazy";parent.append(img)}
          // Mac file paths are not served; show the description instead of a broken image.
          else{const note=document.createElement("span");note.className="image-unavailable";const label=web?"Image not loaded":"Image on the Mac";note.textContent=image[1]?`${label}: ${image[1]}`:label;parent.append(note)}
          cursor+=image[0].length;continue}
        const link=source.slice(cursor).match(/^\\[([^\\]]+)\\]\\(([^)\\s]+)(?:\\s+["'][^"']*["'])?\\)/),linkPreview=link&&inlineImages&&link[2].startsWith("cantrip-preview://image/")?inlineImages.images.get(link[2].slice(24)):null;
        if(linkPreview){flush();parent.append(previewLink(inlineImages.sessionID,linkPreview,link[1]));cursor+=link[0].length;continue}
        const linkURL=link&&safeURL(link[2]);if(linkURL){flush();const anchor=document.createElement("a");anchor.href=linkURL;anchor.target="_blank";anchor.rel="noopener noreferrer";appendInline(anchor,link[1]);parent.append(anchor);cursor+=link[0].length;continue}
        const auto=source.slice(cursor).match(/^<(https?:\\/\\/[^ >]+|mailto:[^ >]+)>/),autoURL=auto&&safeURL(auto[1]);if(autoURL){flush();const anchor=document.createElement("a");anchor.href=autoURL;anchor.target="_blank";anchor.rel="noopener noreferrer";anchor.textContent=auto[1];parent.append(anchor);cursor+=auto[0].length;continue}
        if(source.startsWith("**",cursor)&&paired("**","strong"))continue;if(source.startsWith("__",cursor)&&paired("__","strong"))continue;if(source.startsWith("~~",cursor)&&paired("~~","del"))continue;
        if(source[cursor]==="*"&&paired("*","em"))continue;if(source[cursor]==="_"&&paired("_","em"))continue;
        if(source[cursor]==="\\n"){flush();parent.append(document.createElement("br"));cursor++;continue}plain+=source[cursor++]}
      flush()}
    function listLine(line){const match=line.match(/^(\\s*)([-*+]|\\d+[.)])\\s+(.+)$/);return match?{indent:Math.floor(match[1].length/2),ordered:/^\\d/.test(match[2]),start:parseInt(match[2],10)||1,text:match[3]}:null}
    function tableCells(line){let text=line.trim();if(text.startsWith("|"))text=text.slice(1);if(text.endsWith("|"))text=text.slice(0,-1);return text.split("|").map(cell=>cell.trim())}
    // MCP App views (e.g. Mobbin galleries): each runs in a frame sandboxed to an
    // opaque origin (never allow-same-origin: this page holds the pairing token).
    const mcpMaxHeight=640,mcpApps=new Map(),mcpHeights=new Map(),mcpDark=matchMedia("(prefers-color-scheme: dark)"),mcpCoarse=matchMedia("(pointer: coarse)");
    // Live view of the agent-controlled Chrome under the active reply while it is using browser tools.
    // Hides automatically as soon as browsing finishes or the reply ends. View only.
    const browserCards=new Map();let browserTimer=null,browserViewerTimer=null,browserSeq=0,browserViewerSeq=0,browserViewerBusy=false;
    function browserActivityKey(message){const acts=(message.activities||[]).filter(activity=>activity.browser);return acts.length?acts[acts.length-1].id||String(acts.length):""}
    function isAssistantReply(message){return Boolean(message&&message.role==="assistant"&&!message.childResult)}
    function isLiveBrowserMessage(session,message){if(!session.isStreaming||!isAssistantReply(message))return false;
      const lastAssistant=[...session.messages].reverse().find(isAssistantReply);
      return lastAssistant?.id===message.id&&(message.activities||[]).some(activity=>activity.browser)}
    function browserSlot(session,message){const slot=document.createElement("div");
      slot.dataset.browserMessage=message.id;slot.dataset.browserLive="1";slot.dataset.browserActivityKey=browserActivityKey(message);return slot}
    function browserCard(messageID,live,activityKey){let card=browserCards.get(messageID);
      if(!card){const figure=document.createElement("figure");figure.className="browser-card";figure.hidden=true;const button=document.createElement("button");button.type="button";
        const img=document.createElement("img");img.alt="Agent browser";img.hidden=true;const empty=document.createElement("div");empty.className="browser-empty";empty.textContent="Loading the agent browser…";
        const badge=document.createElement("span");badge.className="browser-badge";const caption=document.createElement("figcaption");button.append(img,empty,badge);figure.append(button,caption);
        card={element:figure,img,empty,badge,caption,button,live:false,loaded:false,inactive:false,activityKey:""};button.onclick=()=>openBrowserViewer();browserCards.set(messageID,card)}
      if(activityKey&&card.activityKey!==activityKey){card.activityKey=activityKey;card.inactive=false;card.loaded=false}
      card.live=live;card.badge.textContent=live?"Live":"Agent Chrome";card.badge.classList.toggle("live",live);
      card.button.setAttribute("aria-label",live?"Agent browser, live. Open full screen":"Agent browser. Open full screen");
      if(!live||card.inactive)card.element.hidden=true;
      if(live&&!card.inactive&&!browserTimer&&!browserBusy)browserTimer=setTimeout(browserTick,50);return card.element}
    async function browserDecode(frame){const url=`data:image/jpeg;base64,${frame.data}`,img=new Image();img.src=url;try{await img.decode()}catch{}return url}
    function browserApply(card,frame,error,url){if(frame){if(frame.active===false){card.inactive=true;card.element.hidden=true;return}
      if(url)card.img.src=url;card.seq=frame.seq;card.img.hidden=false;card.empty.hidden=true;card.caption.textContent=frame.title||frame.url||"";card.loaded=true;card.element.hidden=false}
      else if(error){if(error.status===404){card.inactive=true;card.element.hidden=true;return}
        if(!card.loaded){card.empty.textContent=error.message||String(error);card.empty.hidden=false;card.element.hidden=false}}}
    let browserBusy=false;
    async function browserTick(){browserTimer=null;for(const [key,card] of browserCards)if(!card.element.isConnected)browserCards.delete(key);
      const active=[...browserCards.values()].filter(card=>card.live&&!card.inactive);
      if(!active.length||browserBusy)return;const again=ms=>{if([...browserCards.values()].some(card=>card.live&&!card.inactive)&&!browserTimer)browserTimer=setTimeout(browserTick,ms)};
      if(document.hidden||$("browserViewer").open)return again(900);
      const want=active.filter(card=>{if(!card.loaded)return true;const box=card.element.getBoundingClientRect();return box.bottom>0&&box.top<innerHeight});
      if(!want.length)return again(900);
      const after=want.every(card=>card.loaded)&&browserSeq?`&after=${browserSeq}`:"";browserBusy=true;let next=2000;
      try{const frame=await api(`/api/v1/browser/frame?width=${Math.min(960,Math.round(560*(devicePixelRatio||1)))}${after}`,{wait:true});
        const changed=want.filter(card=>frame.active!==false&&(!Number.isInteger(frame.seq)||card.seq!==frame.seq));const url=changed.length?await browserDecode(frame):null;
        for(const card of want)browserApply(card,frame,null,changed.includes(card)?url:null);
        browserSeq=frame.active===false?0:(Number.isInteger(frame.seq)?frame.seq:0);next=browserSeq?0:900}
      catch(error){for(const card of want)browserApply(card,null,error);browserSeq=0}
      finally{browserBusy=false}
      again(next)}
    function openBrowserViewer(){const viewer=$("browserViewer");if(!viewer.open)viewer.showModal();$("browserViewerError").textContent="";browserViewerSeq=0;browserViewerTick()}
    async function browserViewerTick(){clearTimeout(browserViewerTimer);const viewer=$("browserViewer");if(!viewer.open||browserViewerBusy)return;
      if(document.hidden){browserViewerTimer=setTimeout(browserViewerTick,1000);return}
      browserViewerBusy=true;let next=2000,ended=false;
      try{const frame=await api(`/api/v1/browser/frame?width=${Math.min(1920,Math.round(innerWidth*(devicePixelRatio||1)))}${browserViewerSeq?`&after=${browserViewerSeq}`:""}`,{wait:true});
        if(!viewer.open)return;
        if(!Number.isInteger(frame.seq)||frame.seq!==browserViewerSeq){const url=await browserDecode(frame);if(!viewer.open)return;$("browserViewerImage").src=url}
        ended=frame.active===false;
        $("browserViewerTitle").textContent=ended?`${frame.title||"Agent Chrome"} — Session ended`:`● Live · ${frame.title||"Agent Chrome"} — ${frame.url}`;$("browserViewerError").textContent="";
        browserViewerSeq=Number.isInteger(frame.seq)?frame.seq:0;next=browserViewerSeq?0:350}
      catch(error){if(viewer.open){ended=error?.status===404;$("browserViewerTitle").textContent=ended?"Agent Chrome — Session ended":$("browserViewerTitle").textContent;
        if(!ended||!$("browserViewerImage").src)$("browserViewerError").textContent=ended?"The agent browser session has ended.":(error.message||"The agent browser isn't available.")}}
      finally{browserViewerBusy=false}
      if(viewer.open&&!ended)browserViewerTimer=setTimeout(browserViewerTick,next)}
    function mcpAppSlot(sessionID,app){const slot=document.createElement("div");slot.dataset.mcpSession=sessionID;slot.dataset.mcpApp=JSON.stringify(app);return slot}
    function mcpReconcile(live,staged){
      const nodes=[...staged.childNodes].map(node=>node.dataset?.mcpApp?mcpAppElement(node.dataset.mcpSession,JSON.parse(node.dataset.mcpApp)):node.dataset?.browserMessage?browserCard(node.dataset.browserMessage,node.dataset.browserLive==="1",node.dataset.browserActivityKey||""):node),keep=new Set(nodes);
      for(const child of [...live.childNodes])if(!keep.has(child))child.remove();
      let cursor=live.firstChild;for(const node of nodes){if(node===cursor){cursor=cursor.nextSibling;continue}live.insertBefore(node,cursor)}
      for(const [key,state] of mcpApps)if(!state.element.isConnected){state.stopped=true;mcpApps.delete(key)}}
    async function mcpFetch(path,options={}){const headers={Authorization:`Bearer ${token}`};if(options.body)headers["Content-Type"]="application/json";
      const response=await cluster.request(path,{...options,headers}),data=await response.json().catch(()=>({}));if(!response.ok)throw Error(data.error||`HTTP ${response.status}`);return data}
    function mcpAppElement(sessionID,app){const key=`${sessionID}:${app.id}`;let state=mcpApps.get(key);if(state)return state.element;
      const figure=document.createElement("figure"),caption=document.createElement("figcaption"),status=document.createElement("div"),label=`${app.serverName||"MCP app"} · ${app.title||app.toolName}`;
      figure.className="mcp-app";caption.textContent=label;caption.title=`Interactive view from ${app.serverName||"an MCP server"}, shown in a sandbox`;status.className="mcp-app-status";status.textContent="Loading view…";status.setAttribute("role","status");figure.append(caption,status);
      state={key,app,label,element:figure,status,frame:null,payload:null,base:`/api/v1/sessions/${sessionID}/apps/${encodeURIComponent(app.id)}`,sentData:false,initialized:false,loads:0,stopped:false};
      mcpApps.set(key,state);mcpLoad(state);return figure}
    async function mcpLoad(state){try{state.payload=await mcpFetch(state.base);const view=await mcpFetch(`${state.base}/view`,{method:"POST"});if(state.stopped)return;
        const frame=document.createElement("iframe");frame.setAttribute("sandbox","allow-scripts allow-forms");frame.setAttribute("referrerpolicy","no-referrer");
        if((state.payload.permissions||[]).includes("clipboardWrite"))frame.setAttribute("allow","clipboard-write");
        frame.title=`Interactive view: ${state.label}`;frame.style.height=`${mcpHeights.get(state.key)||150}px`;frame.src=view.url;
        frame.addEventListener("load",()=>{if(++state.loads>1)mcpStop(state,"This view tried to leave its page, so it was closed. Reload the conversation to show it again.")});
        state.frame=frame;state.status.replaceWith(frame);new ResizeObserver(()=>mcpContext(state,{containerDimensions:{width:frame.clientWidth,maxHeight:mcpMaxHeight}})).observe(frame)}
      catch(error){state.status.textContent=`Could not load this view: ${error.message}`}}
    function mcpStop(state,reason){state.stopped=true;state.frame?.remove();state.frame=null;state.status.textContent=reason;state.element.append(state.status)}
    function mcpSend(state,message){state.frame?.contentWindow?.postMessage({jsonrpc:"2.0",...message},"*")}
    function mcpContext(state,changes){if(state.initialized&&!state.stopped)mcpSend(state,{method:"ui/notifications/host-context-changed",params:changes})}
    mcpDark.addEventListener("change",()=>{for(const state of mcpApps.values())mcpContext(state,{theme:mcpDark.matches?"dark":"light"})});
    function mcpText(content){const blocks=Array.isArray(content)?content:content&&typeof content==="object"?[content]:[];
      return blocks.filter(block=>block?.type==="text"&&typeof block.text==="string").map(block=>block.text).join("\\n\\n").trim()}
    function mcpMessageText(text){return text.replace(/[\\u00AD\\u061C\\u180E\\u200B-\\u200F\\u202A-\\u202E\\u2060-\\u2064\\u2066-\\u206F\\uFEFF]/g,"").replace(/[^\\S\\n]+/g," ").replace(/ *\\n\\s*\\n\\s*/g,"\\n\\n").trim().slice(0,2000)}
    function mcpExternalURL(raw){try{const url=new URL(String(raw));return (url.protocol==="https:"||url.protocol==="http:")&&url.hostname&&!url.username&&!url.password?url.href:null}catch{return null}}
    function mcpOpen(state,url){const link=document.createElement("a");link.href=url;link.target="_blank";link.rel="noopener noreferrer";link.click();
      let note=state.element.querySelector(".mcp-app-link");if(!note){note=document.createElement("a");note.className="mcp-app-link";note.target="_blank";note.rel="noopener noreferrer";state.element.append(note)}
      note.href=url;note.textContent=`Open ${new URL(url).host} ↗`}
    function mcpInitialize(state){const payload=state.payload,permissions=Object.fromEntries((payload.permissions||[]).map(name=>[name,{}]));let tool;try{tool=JSON.parse(payload.tool)}catch{tool={name:payload.toolName,inputSchema:{type:"object"}}}
      return {protocolVersion:"2026-01-26",hostInfo:{name:"Cantrip Remote",version:"1.0"},
        hostCapabilities:{openLinks:{},logging:{},serverTools:{},serverResources:{},message:{text:{}},updateModelContext:{text:{},structuredContent:{}},sandbox:{csp:payload.csp||{},permissions}},
        hostContext:{toolInfo:{tool},theme:mcpDark.matches?"dark":"light",displayMode:"inline",availableDisplayModes:["inline"],containerDimensions:{width:state.frame.clientWidth,maxHeight:mcpMaxHeight},
          locale:navigator.language,timeZone:Intl.DateTimeFormat().resolvedOptions().timeZone,userAgent:"Cantrip Remote",platform:mcpCoarse.matches?"mobile":"web",
          deviceCapabilities:{touch:mcpCoarse.matches,hover:matchMedia("(hover: hover)").matches},styles:{variables:{"--font-sans":"-apple-system, BlinkMacSystemFont, system-ui, sans-serif","--font-mono":"ui-monospace, Menlo, monospace"}}}}}
    function mcpPost(state,path,body){return mcpFetch(`${state.base}/${path}`,{method:"POST",body:JSON.stringify(body)})}
    function mcpReceive(state,message){if(!message||message.jsonrpc!=="2.0"||typeof message.method!=="string"||state.stopped||!state.payload)return;
      const params=message.params&&typeof message.params==="object"?message.params:{},id=message.id;
      if(id===undefined){if(message.method==="ui/notifications/initialized"){state.initialized=true;if(!state.sentData){state.sentData=true;let input={},result={content:[]};try{input=JSON.parse(state.payload.toolInput);result=JSON.parse(state.payload.toolResult)}catch{}
          mcpSend(state,{method:"ui/notifications/tool-input",params:{arguments:input}});mcpSend(state,{method:"ui/notifications/tool-result",params:result})}}
        else if(message.method==="ui/notifications/size-changed"&&Number(params.height)>0&&state.frame){const height=Math.min(mcpMaxHeight,Math.max(48,Math.ceil(Number(params.height))));state.frame.style.height=`${height}px`;mcpHeights.set(state.key,height)}
        else if(message.method==="notifications/message")console.debug(`${state.app.serverName} view:`,params.data);return}
      if(typeof id!=="string"&&typeof id!=="number")return;
      const reply=result=>mcpSend(state,{id,result}),fail=(code,text)=>mcpSend(state,{id,error:{code,message:text}});
      switch(message.method){
        case "ui/initialize":state.initialized=false;state.sentData=false;reply(mcpInitialize(state));break;
        case "ping":reply({});break;
        case "ui/request-display-mode":reply({mode:"inline"});break;
        case "ui/open-link":{const url=mcpExternalURL(params.url);if(!url){fail(-32602,"Invalid URL");break}mcpOpen(state,url);reply({});break}
        case "ui/message":{const text=mcpMessageText(mcpText(params.content));if((params.role&&params.role!=="user")||!text){fail(-32602,"Invalid message format");break}
          if(!confirm(`Send this message from ${state.app.serverName||"the MCP app"} to the model as your next message?\\n\\n${text}`)){fail(-32000,"Message sending denied");break}
          mcpPost(state,"message",{text}).then(()=>reply({}),error=>fail(-32000,error.message));break}
        case "ui/update-model-context":{const parts=[mcpText(params.content)];if(params.structuredContent&&typeof params.structuredContent==="object"&&Object.keys(params.structuredContent).length)parts.push(JSON.stringify(params.structuredContent));
          const text=parts.filter(Boolean).join("\\n").slice(0,8000);mcpPost(state,"context",{text:text||null}).then(()=>reply({}),error=>fail(-32000,error.message));break}
        case "tools/call":case "tools/list":case "resources/read":mcpPost(state,"request",{method:message.method,params}).then(data=>reply(data.result||{}),error=>fail(-32000,error.message));break;
        default:fail(-32601,`Method not found: ${message.method}`)}}
    window.addEventListener("message",event=>{for(const state of mcpApps.values())if(state.frame&&event.source===state.frame.contentWindow){mcpReceive(state,event.data);return}});
    // Mac images (generated previews, iPhone uploads) load through the paired API as
    // data URLs. Each keeps one element so transcript re-renders never refetch or flicker.
    const macImages=new Map(),macImageStates=new WeakMap(),macImageData=new Map();let inlineImages=null,textOnlyImages=false,viewerState=null,viewerRequest=0;
    const macImageObserver="IntersectionObserver" in window?new IntersectionObserver(entries=>{for(const entry of entries)if(entry.isIntersecting){macImageObserver.unobserve(entry.target);const state=macImageStates.get(entry.target);if(state)loadMacImage(state)}},{rootMargin:"900px 0px"}):null;
    function macImagePath(sessionID,id,full){return `/api/v1/sessions/${encodeURIComponent(sessionID)}/${id.startsWith("previews/")?"":"attachments/"}${id.split("/").map(encodeURIComponent).join("/")}${full?"":"/thumbnail"}`}
    function macImage(sessionID,image,kind,label){const key=`${sessionID}:${image.id}`;let state=macImages.get(key);
      if(!state){const button=document.createElement("button"),status=document.createElement("span");button.type="button";button.className=`mac-image ${kind}`;status.className="mac-image-status";status.textContent=kind==="preview"?"Loading preview…":"Loading…";button.append(status);
        state={key,sessionID,id:image.id,kind,label,button,status,img:null,loading:false,error:null};macImageStates.set(button,state);macImages.set(key,state);
        button.onclick=()=>{if(state.img)openImageViewer(state);else if(state.error)loadMacImage(state)};
        if(macImageObserver)macImageObserver.observe(button);else loadMacImage(state)}
      state.label=label;macImageLabel(state);return state.button}
    // A Markdown link to a Mac image opens the same full-size viewer as an inline preview.
    function previewLink(sessionID,image,text){const button=document.createElement("button");button.type="button";button.className="preview-link";button.setAttribute("aria-haspopup","dialog");appendInline(button,text);
      const label=image.altText||button.textContent||"Preview";button.onclick=()=>{const key=`${sessionID}:${image.id}`;openImageViewer(macImages.get(key)||{key,sessionID,id:image.id,kind:"preview",label,img:null})};return button}
    function macImageLabel(state){state.button.setAttribute("aria-label",state.error?`${state.label}. Could not load. Activate to retry.`:state.img?`${state.label}. Open full size.`:`${state.label}. Loading.`);if(state.img)state.img.alt=state.label}
    async function loadMacImage(state){if(state.loading||state.img)return;state.loading=true;state.error=null;state.button.classList.remove("failed");state.status.textContent=state.kind==="preview"?"Loading preview…":"Loading…";macImageLabel(state);const requestToken=token;
      try{let url=macImageData.get(state.key);if(!url){const data=await mcpFetch(macImagePath(state.sessionID,state.id,false));url=`data:image/jpeg;base64,${data.data}`}
        if(requestToken!==token)return;macImageData.delete(state.key);macImageData.set(state.key,url);while(macImageData.size>48)macImageData.delete(macImageData.keys().next().value);
        const img=document.createElement("img");img.src=url;await img.decode().catch(()=>{});state.img=img;state.status.replaceWith(img);state.button.removeAttribute("title");
        if(followOutput&&state.button.isConnected){const root=document.scrollingElement||document.documentElement;root.scrollTop=root.scrollHeight}}
      catch(error){if(requestToken!==token)return;state.error=error.message||"Could not load the image.";state.button.classList.add("failed");state.status.textContent=state.kind==="preview"?`Preview unavailable. ${state.error} Tap or click to retry.`:"Retry";state.button.title=state.error}
      finally{state.loading=false;macImageLabel(state)}}
    function pruneMacImages(){for(const [key,state] of macImages)if(!state.button.isConnected){macImageObserver?.unobserve(state.button);macImages.delete(key)}}
    function clearMacImages(){for(const state of macImages.values())macImageObserver?.unobserve(state.button);macImages.clear();macImageData.clear();if($("imageViewer").open)$("imageViewer").close()}
    function appendAttachments(parent,sessionID,images){const grid=document.createElement("div");grid.className="mac-image-grid";images.forEach((image,index)=>grid.append(macImage(sessionID,image,"attachment",`Attached image ${index+1}`)));parent.append(grid)}
    function setImageZoom(zoomed,point){const viewer=$("imageViewer"),stage=$("imageStage"),img=$("imageFull");if(!img.naturalWidth)return;const before=img.getBoundingClientRect();
      viewer.classList.toggle("zoomed",zoomed);$("imageZoom").textContent=zoomed?"Fit to screen":"Actual size";$("imageZoom").setAttribute("aria-pressed",String(zoomed));
      if(zoomed&&point&&before.width){const x=(point.x-before.left)/before.width,y=(point.y-before.top)/before.height;stage.scrollLeft=x*img.naturalWidth-stage.clientWidth/2;stage.scrollTop=y*img.naturalHeight-stage.clientHeight/2}
      else if(zoomed){stage.scrollLeft=(stage.scrollWidth-stage.clientWidth)/2;stage.scrollTop=(stage.scrollHeight-stage.clientHeight)/2}}
    function updateImageZoomControl(){const stage=$("imageStage"),img=$("imageFull"),fits=!img.naturalWidth||(img.naturalWidth<=stage.clientWidth&&img.naturalHeight<=stage.clientHeight);$("imageZoom").disabled=fits&&!$("imageViewer").classList.contains("zoomed");$("imageCopy").disabled=!img.naturalWidth;img.style.cursor=fits?"default":""}
    async function copyViewerImage(){const img=$("imageFull"),btn=$("imageCopy");if(!img.naturalWidth)return;btn.disabled=true;try{if(!navigator.clipboard?.write||typeof ClipboardItem==="undefined")throw new Error("Clipboard image copy isn't available in this browser.");const canvas=document.createElement("canvas");canvas.width=img.naturalWidth;canvas.height=img.naturalHeight;const ctx=canvas.getContext("2d");if(!ctx)throw new Error("No drawing surface.");ctx.drawImage(img,0,0);const png=await new Promise((resolve,reject)=>canvas.toBlob(b=>b?resolve(b):reject(new Error("Could not encode PNG.")),"image/png"));await navigator.clipboard.write([new ClipboardItem({"image/png":png})]);btn.textContent="Copied";setTimeout(()=>{if(btn.textContent==="Copied")btn.textContent="Copy"},1500)}catch(error){$("imageStatus").textContent=`Could not copy image: ${error.message||"permission denied"}`}finally{btn.disabled=!img.naturalWidth}}
    async function loadViewerImage(){const state=viewerState,request=++viewerRequest,requestToken=token,img=$("imageFull");if(!state)return;$("imageRetry").classList.add("hidden");$("imageStatus").textContent=state.img?"":"Loading image…";
      try{const src=state.load?await state.load():`data:image/jpeg;base64,${(await mcpFetch(macImagePath(state.sessionID,state.id,true))).data}`;if(request!==viewerRequest||requestToken!==token||!$("imageViewer").open)return;img.src=src;const decoded=await img.decode().then(()=>true,()=>false);
        if(request!==viewerRequest)return;if(!decoded){if(state.img)img.src=state.img.src;else img.classList.add("hidden");$("imageStatus").textContent=state.img?"Showing a smaller copy. This browser can't display the full image.":"This browser can't display this image.";updateImageZoomControl();return}$("imageStatus").textContent="";img.classList.remove("hidden");updateImageZoomControl()}
      catch(error){if(request!==viewerRequest||requestToken!==token)return;$("imageStatus").textContent=state.img?`Showing a smaller copy. The full image could not load: ${error.message}`:`Image unavailable. ${error.message}`;$("imageRetry").classList.remove("hidden");if(!state.img)img.classList.add("hidden")}}
    function openImageViewer(state){viewerState=state;const img=$("imageFull");$("imageViewer").classList.remove("zoomed");$("imageZoom").textContent="Actual size";$("imageZoom").setAttribute("aria-pressed","false");$("imageCopy").textContent="Copy";$("imageCopy").disabled=!state.img;
      $("imageViewerTitle").textContent=state.kind==="preview"?(state.label||"Preview"):state.label;img.alt=state.label;img.classList.toggle("hidden",!state.img);if(state.img)img.src=state.img.src;else img.removeAttribute("src");
      $("imageViewer").showModal();$("imageDone").focus();updateImageZoomControl();loadViewerImage()}
    $("imageDone").onclick=()=>$("imageViewer").close();$("imageRetry").onclick=()=>loadViewerImage();$("imageCopy").onclick=()=>copyViewerImage();$("imageZoom").onclick=()=>setImageZoom(!$("imageViewer").classList.contains("zoomed"));
    $("imageFull").addEventListener("click",event=>{if(!$("imageZoom").disabled)setImageZoom(!$("imageViewer").classList.contains("zoomed"),{x:event.clientX,y:event.clientY})});
    $("imageViewer").addEventListener("keydown",event=>{if((event.metaKey||event.ctrlKey)&&event.key.toLowerCase()==="c"&&!$("imageCopy").disabled){event.preventDefault();copyViewerImage()}});$("imageViewer").addEventListener("close",()=>{viewerRequest++;viewerState=null;$("imageFull").removeAttribute("src");$("imageStatus").textContent="";$("imageCopy").textContent="Copy";$("imageCopy").disabled=true;$("imageViewer").classList.remove("zoomed")});
    addEventListener("resize",()=>{if($("imageViewer").open)updateImageZoomControl()});
    function appendProse(parent,source){const prose=document.createElement("div");prose.className="prose";const cleaned=typeof stripHiddenProtocolFences==="function"?stripHiddenProtocolFences(String(source||""),true):String(source||"");const lines=cleaned.split("\\n");let index=0,paragraph=[];
      const flush=()=>{if(!paragraph.length)return;const p=document.createElement("p");appendInline(p,paragraph.join(" "));prose.append(p);paragraph=[]};
      while(index<lines.length){const line=lines[index],trimmed=line.trim();if(!trimmed){flush();index++;continue}
        if(trimmed.startsWith("```")){flush();index++;const codeLines=[];while(index<lines.length&&!lines[index].trim().startsWith("```"))codeLines.push(lines[index++]);if(index<lines.length)index++;const pre=document.createElement("pre"),code=document.createElement("code");code.textContent=codeLines.join("\\n");pre.append(code);prose.append(pre);continue}
        const heading=trimmed.match(/^(#{1,6})\\s+(.+)$/);if(heading){flush();const level=Math.min(3,heading[1].length),node=document.createElement(`h${level}`);appendInline(node,heading[2]);prose.append(node);index++;continue}
        if(/^(---+|\\*\\*\\*+|___+)$/.test(trimmed)){flush();prose.append(document.createElement("hr"));index++;continue}
        if(trimmed.startsWith(">")){flush();const quoted=[];while(index<lines.length&&lines[index].trim().startsWith(">"))quoted.push(lines[index++].trim().replace(/^>\\s?/,""));const quote=document.createElement("blockquote");appendProse(quote,quoted.join("\\n"));prose.append(quote);continue}
        if(trimmed.includes("|")&&index+1<lines.length&&/^\\s*\\|?\\s*:?-+:?\\s*(\\|\\s*:?-+:?\\s*)+\\|?\\s*$/.test(lines[index+1])){flush();const table=document.createElement("table"),head=document.createElement("thead"),headRow=document.createElement("tr");for(const cell of tableCells(line)){const th=document.createElement("th");appendInline(th,cell);headRow.append(th)}head.append(headRow);table.append(head);index+=2;const body=document.createElement("tbody");while(index<lines.length&&lines[index].includes("|")&&lines[index].trim()){const row=document.createElement("tr");for(const cell of tableCells(lines[index++])){const td=document.createElement("td");appendInline(td,cell);row.append(td)}body.append(row)}table.append(body);prose.append(table);continue}
        const item=listLine(line);if(item){flush();const list=document.createElement(item.ordered?"ol":"ul");if(item.ordered)list.start=item.start;while(index<lines.length){const next=listLine(lines[index]);if(!next||next.ordered!==item.ordered)break;const li=document.createElement("li");li.style.marginLeft=`${next.indent*16}px`;appendInline(li,next.text);list.append(li);index++}prose.append(list);continue}
        paragraph.push(trimmed);index++}flush();parent.append(prose)}
    const subagentStatusText={queued:"Queued",running:"Running",idle:"Waiting",completed:"Done",failed:"Failed",cancelled:"Stopped"},subagentErrors=new Map();
    function subagentActive(agent){return agent.status==="queued"||agent.status==="running"||agent.status==="idle"}
    function subagentName(agent){return agent.name||(agent.agentType?agent.agentType.split("-").map(word=>word.charAt(0).toUpperCase()+word.slice(1)).join(" "):"Subagent")}
    function subagentElapsed(agent,now=Date.now()/1000){const seconds=Math.max(0,Math.floor((agent.finishedAt??now)-(agent.startedAt??now)));if(seconds<60)return `${seconds}s`;if(seconds<3600)return `${Math.floor(seconds/60)}m ${String(seconds%60).padStart(2,"0")}s`;return `${Math.floor(seconds/3600)}h ${String(Math.floor(seconds%3600/60)).padStart(2,"0")}m`}
    function subagentTokens(tokens){return tokens<1000?`${tokens} tokens`:tokens<1000000?`${(tokens/1000).toFixed(1)}k tokens`:`${(tokens/1000000).toFixed(1)}M tokens`}
    function subagentMeta(agent){const parts=[subagentStatusText[agent.status]||"Working",subagentElapsed(agent)];if(agent.steps>0)parts.push(`${agent.steps} ${agent.steps===1?"step":"steps"}`);if(agent.tokens>0)parts.push(subagentTokens(agent.tokens));if(agent.model)parts.push(agent.effort?`${agent.model} (${agent.effort})`:agent.model);return parts.join(" · ")}
    function subagentIcon(status){const state=status==="completed"?"succeeded":status==="queued"||status==="idle"||status==="running"||status==="failed"||status==="cancelled"?status:"running",icon=statusIcon(state==="idle"||state==="queued"?"idle":state);if(state==="idle")icon.textContent="‖";if(state==="queued")icon.textContent="◷";icon.setAttribute("aria-hidden","true");return icon}
    async function stopSubagent(sessionID,agent,button){if(!confirm(`Stop ${subagentName(agent)}? The rest of the reply keeps going.`))return;const requestToken=token;button.disabled=true;subagentErrors.delete(agent.agentID);
      try{const data=await api(`/api/v1/sessions/${encodeURIComponent(sessionID)}/subagents/${encodeURIComponent(agent.agentID)}/cancel`,{method:"POST",body:"{}"});if(data&&data.cancelled===false)subagentErrors.set(agent.agentID,"It had already finished.")}
      catch(error){if(token===requestToken)subagentErrors.set(agent.agentID,error.message||"Could not stop this subagent.")}finally{button.disabled=false;if(token===requestToken){renderedPayload=null;await refresh()}}}
    function subagentCard(sessionID,agent,messageID){const card=document.createElement("section"),active=subagentActive(agent),name=subagentName(agent);card.className=`subagent${active?" active":""}`;card.setAttribute("aria-label",`${name} subagent, ${subagentMeta(agent)}`);
      const head=document.createElement("div");head.className="subagent-head";head.append(subagentIcon(agent.status));const title=document.createElement("div");title.className="subagent-title";const strong=document.createElement("strong");strong.textContent=name;title.append(strong);
      for(const label of [agent.agentType,agent.background?"Background":""]){if(!label)continue;const badge=document.createElement("span");badge.className="subagent-badge";badge.textContent=label;title.append(badge)}head.append(title);
      if(active&&agent.canCancel){const stop=document.createElement("button");stop.className="control subagent-stop";stop.textContent="Stop";stop.title="Stop only this subagent. The reply keeps going.";stop.setAttribute("aria-label",`Stop ${name}`);stop.onclick=()=>stopSubagent(sessionID,agent,stop);head.append(stop)}card.append(head);
      const body=document.createElement("div");body.className="subagent-body";const line=(className,text)=>{const element=document.createElement("div");element.className=className;element.textContent=text;body.append(element);return element};
      if(agent.summary&&agent.summary!==agent.name)line("subagent-summary",agent.summary);if(agent.status==="queued")line("subagent-queued","Starts when the main agent waits for it or finishes its turn.");const now=agent.intent||agent.currentStep;if(agent.status==="running"&&now)line("subagent-now",`Now: ${now}`);
      const meta=line("subagent-meta",subagentMeta(agent));if(active)meta.dataset.live=JSON.stringify({status:agent.status,startedAt:agent.startedAt,steps:agent.steps,tokens:agent.tokens,model:agent.model,effort:agent.effort});
      if(agent.error)line("subagent-error",`⚠ ${agent.error}`);const stopError=subagentErrors.get(agent.agentID);if(stopError)line("subagent-error",stopError);
      const steps=agent.recentSteps||[];if(steps.length||agent.latestMessage){const details=remember(document.createElement("details"),`subagent:${messageID}:${agent.id}`);details.className="disclosure";const summary=document.createElement("summary");summary.textContent=steps.length?(agent.steps>steps.length?`Latest ${steps.length} of ${agent.steps} steps`:`${steps.length} ${steps.length===1?"step":"steps"}`):"Latest message";details.append(summary);
        const inner=document.createElement("div");inner.className="disclosure-body";if(agent.latestMessage){const latest=document.createElement("p");latest.className="subagent-latest";latest.textContent=agent.latestMessage;inner.append(latest)}
        for(const step of steps){const row=document.createElement("div");row.className="subagent-step";row.append(statusIcon(step.state||"running"));const text=document.createElement("span");text.className="step-title";text.textContent=step.title||step.toolName;const tool=document.createElement("span");tool.className="tool-name";tool.textContent=step.toolName||"";row.append(text,tool);inner.append(row)}details.append(inner);body.append(details)}
      card.append(body);return card}
    function appendSubagents(parent,agents,sessionID,messageID,block=0){if(!agents.length)return;const box=document.createElement("div");box.className="subagents";const active=agents.filter(subagentActive),finished=agents.filter(agent=>!subagentActive(agent));
      if(agents.length<=3){for(const agent of agents)box.append(subagentCard(sessionID,agent,messageID))}
      else{for(const agent of active)box.append(subagentCard(sessionID,agent,messageID));if(finished.length){const details=remember(document.createElement("details"),`subagents:${messageID}${block?`:${block}`:""}`);details.className="disclosure";const summary=document.createElement("summary");summary.textContent=`${finished.length} finished ${finished.length===1?"subagent":"subagents"}`;details.append(summary);const inner=document.createElement("div");inner.className="subagents";for(const agent of finished)inner.append(subagentCard(sessionID,agent,messageID));details.append(inner);box.append(details)}}
      parent.append(box)}
    // A finished card follows the reply block that was streaming when its agent ended (split as in ReplyBlocks.swift).
    function replyBlockStarts(text){const starts=[];let offset=0,fence="",afterBlank=true;for(const line of text.split("\\n")){const trimmed=line.trim();if(fence){if(trimmed.startsWith(fence))fence="";afterBlank=false}else if(!trimmed)afterBlank=true;else{if(afterBlank)starts.push(offset);afterBlank=false;if(trimmed.startsWith("```")||trimmed.startsWith("~~~"))fence=trimmed.slice(0,3)}offset+=line.length+1}return starts}
    const linkImageCache=new Map(),mapTileCache=new Map(),placeCardState=new Map();
    async function loadLinkPreviewImage(id,img){if(!id)return;const cached=linkImageCache.get(id);if(cached){img.src=cached;return}const requestToken=token;
      try{const data=await api(`/api/v1/link-previews/image?id=${encodeURIComponent(id)}`);if(token!==requestToken||!data?.data)return;const src=`data:image/jpeg;base64,${data.data}`;linkImageCache.set(id,src);if(img.isConnected)img.src=src}catch{}}
    function lonToWorldX(lon,z){return((lon+180)/360)*256*Math.pow(2,z)}
    function latToWorldY(lat,z){const clamped=Math.max(-85.0511,Math.min(85.0511,lat)),rad=clamped*Math.PI/180;return((1-Math.log(Math.tan(rad)+1/Math.cos(rad))/Math.PI)/2)*256*Math.pow(2,z)}
    function worldXToLon(x,z){return(x/(256*Math.pow(2,z)))*360-180}
    function worldYToLat(y,z){const n=Math.PI-2*Math.PI*y/(256*Math.pow(2,z));return(180/Math.PI)*Math.atan(0.5*(Math.exp(n)-Math.exp(-n)))}
    async function loadMapTile(z,x,y,img){const key=`${z}/${x}/${y}`,cached=mapTileCache.get(key);if(cached){img.src=cached;return}const requestToken=token;
      try{const data=await api(`/api/v1/map-tile?format=json&z=${z}&x=${x}&y=${y}`);if(token!==requestToken||!data?.data)return;const src=`data:image/png;base64,${data.data}`;mapTileCache.set(key,src);if(img.isConnected)img.src=src}catch{}}
    function initialPlaceZoom(places){if(!places||places.length<=1)return 14;let minLat=90,maxLat=-90,minLon=180,maxLon=-180;
      for(const p of places){minLat=Math.min(minLat,p.latitude);maxLat=Math.max(maxLat,p.latitude);minLon=Math.min(minLon,p.longitude);maxLon=Math.max(maxLon,p.longitude)}
      const span=Math.max(maxLat-minLat,maxLon-minLon);if(span>0.5)return 10;if(span>0.2)return 11;if(span>0.08)return 12;if(span>0.03)return 13;return 14}
    // Cards (docs/cards.md): every card under a reply is blocks; one function per block, nothing per card type.
    // Lucide outlines (ISC) for the SF Symbol names cards use; constants, never reply data.
    const cardIcons={"sun.max.fill":"<circle cx='12' cy='12' r='4'/><path d='M12 2v2'/><path d='M12 20v2'/><path d='m4.93 4.93 1.41 1.41'/><path d='m17.66 17.66 1.41 1.41'/><path d='M2 12h2'/><path d='M20 12h2'/><path d='m6.34 17.66-1.41 1.41'/><path d='m19.07 4.93-1.41 1.41'/>","moon.stars.fill":"<path d='M18 5h4'/><path d='M20 3v4'/><path d='M20.985 12.486a9 9 0 1 1-9.473-9.472c.405-.022.617.46.402.803a6 6 0 0 0 8.268 8.268c.344-.215.825-.004.803.401'/>","cloud.sun.fill":"<path d='M12 2v2'/><path d='m4.93 4.93 1.41 1.41'/><path d='M20 12h2'/><path d='m19.07 4.93-1.41 1.41'/><path d='M15.947 12.65a4 4 0 0 0-5.925-4.128'/><path d='M13 22H7a5 5 0 1 1 4.9-6H13a3 3 0 0 1 0 6Z'/>","cloud.moon.fill":"<path d='M13 16a3 3 0 0 1 0 6H7a5 5 0 1 1 4.9-6z'/><path d='M18.376 14.512a6 6 0 0 0 3.461-4.127c.148-.625-.659-.97-1.248-.714a4 4 0 0 1-5.259-5.26c.255-.589-.09-1.395-.716-1.248a6 6 0 0 0-4.594 5.36'/>","cloud.fill":"<path d='M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9Z'/>","cloud.fog.fill":"<path d='M4 14.899A7 7 0 1 1 15.71 8h1.79a4.5 4.5 0 0 1 2.5 8.242'/><path d='M16 17H7'/><path d='M17 21H9'/>","cloud.drizzle.fill":"<path d='M4 14.899A7 7 0 1 1 15.71 8h1.79a4.5 4.5 0 0 1 2.5 8.242'/><path d='M8 19v1'/><path d='M8 14v1'/><path d='M16 19v1'/><path d='M16 14v1'/><path d='M12 21v1'/><path d='M12 16v1'/>","cloud.rain.fill":"<path d='M4 14.899A7 7 0 1 1 15.71 8h1.79a4.5 4.5 0 0 1 2.5 8.242'/><path d='M16 14v6'/><path d='M8 14v6'/><path d='M12 16v6'/>","cloud.heavyrain.fill":"<path d='M4 14.899A7 7 0 1 1 15.71 8h1.79a4.5 4.5 0 0 1 2.5 8.242'/><path d='m9.2 22 3-7'/><path d='m9 13-3 7'/><path d='m17 13-3 7'/>","cloud.sleet.fill":"<path d='M4 14.899A7 7 0 1 1 15.71 8h1.79a4.5 4.5 0 0 1 2.5 8.242'/><path d='M8 15h.01'/><path d='M8 19h.01'/><path d='M12 17h.01'/><path d='M12 21h.01'/><path d='M16 15h.01'/><path d='M16 19h.01'/>","cloud.snow.fill":"<path d='M4 14.899A7 7 0 1 1 15.71 8h1.79a4.5 4.5 0 0 1 2.5 8.242'/><path d='M8 15h.01'/><path d='M8 19h.01'/><path d='M12 17h.01'/><path d='M12 21h.01'/><path d='M16 15h.01'/><path d='M16 19h.01'/>","cloud.sun.rain.fill":"<path d='M12 2v2'/><path d='m4.93 4.93 1.41 1.41'/><path d='M20 12h2'/><path d='m19.07 4.93-1.41 1.41'/><path d='M15.947 12.65a4 4 0 0 0-5.925-4.128'/><path d='M3 20a5 5 0 1 1 8.9-4H13a3 3 0 0 1 2 5.24'/><path d='M11 20v2'/><path d='M7 19v2'/>","cloud.moon.rain.fill":"<path d='M11 20v2'/><path d='M18.376 14.512a6 6 0 0 0 3.461-4.127c.148-.625-.659-.97-1.248-.714a4 4 0 0 1-5.259-5.26c.255-.589-.09-1.395-.716-1.248a6 6 0 0 0-4.594 5.36'/><path d='M3 20a5 5 0 1 1 8.9-4H13a3 3 0 0 1 2 5.24'/><path d='M7 19v2'/>","cloud.bolt.rain.fill":"<path d='M6 16.326A7 7 0 1 1 15.71 8h1.79a4.5 4.5 0 0 1 .5 8.973'/><path d='m13 12-3 5h4l-3 5'/>","cloud.hail.fill":"<path d='M4 14.899A7 7 0 1 1 15.71 8h1.79a4.5 4.5 0 0 1 2.5 8.242'/><path d='M16 14v2'/><path d='M8 14v2'/><path d='M16 20h.01'/><path d='M8 20h.01'/><path d='M12 16v2'/><path d='M12 22h.01'/>","airplane":"<path d='M17.8 19.2 16 11l3.5-3.5C21 6 21.5 4 21 3c-1-.5-3 0-4.5 1.5L13 8 4.8 6.2c-.5-.1-.9.1-1.1.5l-.3.5c-.2.5-.1 1 .3 1.3L9 12l-2 3H4l-1 1 3 2 2 3 1-1v-3l3-2 3.5 5.3c.3.4.8.5 1.3.3l.5-.2c.4-.3.6-.7.5-1.2z'/>","link":"<path d='M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71'/><path d='M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71'/>","star.fill":"<path d='M11.525 2.295a.53.53 0 0 1 .95 0l2.31 4.679a2.123 2.123 0 0 0 1.595 1.16l5.166.756a.53.53 0 0 1 .294.904l-3.736 3.638a2.123 2.123 0 0 0-.611 1.878l.882 5.14a.53.53 0 0 1-.771.56l-4.618-2.428a2.122 2.122 0 0 0-1.973 0L6.396 21.01a.53.53 0 0 1-.77-.56l.881-5.139a2.122 2.122 0 0 0-.611-1.879L2.16 9.795a.53.53 0 0 1 .294-.906l5.165-.755a2.122 2.122 0 0 0 1.597-1.16z'/>","shippingbox.fill":"<path d='M11 21.73a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73z'/><path d='M12 22V12'/><polyline points='3.29 7 12 12 20.71 7'/><path d='m7.5 4.27 9 5.15'/>","location.fill":"<polygon points='3 11 22 2 13 21 11 13 3 11'/>","exclamationmark.icloud":"<path d='M12 12v4'/><path d='M12 20h.01'/><path d='M8.128 16.949A7 7 0 1 1 15.71 8h1.79a1 1 0 0 1 0 9h-1.642'/>","phone":"<path d='M13.832 16.568a1 1 0 0 0 1.213-.303l.355-.465A2 2 0 0 1 17 15h3a2 2 0 0 1 2 2v3a2 2 0 0 1-2 2A18 18 0 0 1 2 4a2 2 0 0 1 2-2h3a2 2 0 0 1 2 2v3a2 2 0 0 1-.8 1.6l-.468.351a1 1 0 0 0-.292 1.233 14 14 0 0 0 6.392 6.384'/>","globe":"<circle cx='12' cy='12' r='10'/><path d='M12 2a14.5 14.5 0 0 0 0 20 14.5 14.5 0 0 0 0-20'/><path d='M2 12h20'/>","arrow.up.right":"<path d='M7 7h10v10'/><path d='M7 17 17 7'/>","directions":"<polygon points='12 2 19 21 12 17 5 21 12 2'/>","mappin":"<path d='M20 10c0 4.993-5.539 10.193-7.399 11.799a1 1 0 0 1-1.202 0C9.539 20.193 4 14.993 4 10a8 8 0 0 1 16 0'/><circle cx='12' cy='10' r='3'/>","clock":"<circle cx='12' cy='12' r='10'/><path d='M12 6v6l4 2'/>","calendar":"<path d='M8 2v3'/><path d='M16 2v3'/><rect x='3' y='3' width='18' height='18' rx='2'/><path d='M3 9h18'/>","checkmark.circle":"<circle cx='12' cy='12' r='10'/><path d='m16 9-5.5 5.5L8 12'/>","exclamationmark.triangle":"<path d='m21.73 18-8-14a2 2 0 0 0-3.48 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3'/><path d='M12 9v4'/><path d='M12 17h.01'/>","info.circle":"<circle cx='12' cy='12' r='10'/><path d='M12 16v-4'/><path d='M12 8h.01'/>","dollarsign.circle":"<circle cx='12' cy='12' r='10'/><path d='M16 8h-6a2 2 0 1 0 0 4h4a2 2 0 1 1 0 4H8'/><path d='M12 18V6'/>","cart":"<path d='m2.05 2.05 1.099-.028a1 1 0 0 1 1.008.815l2.69 14.347A1 1 0 0 0 7.83 18H18'/><path d='M4.563 5h16.435a1 1 0 0 1 .981 1.204l-1.026 6.226A2 2 0 0 1 18.962 14H6.25'/><circle cx='18' cy='20' r='2'/><circle cx='8' cy='20' r='2'/>","bus":"<path d='M8 6v6'/><path d='M15 6v6'/><path d='M2 12h19.6'/><path d='M18 18h3s.5-1.7.8-2.8c.1-.4.2-.8.2-1.2 0-.4-.1-.8-.2-1.2l-1.4-5C20.1 6.8 19.1 6 18 6H4a2 2 0 0 0-2 2v10h3'/><circle cx='7' cy='18' r='2'/><path d='M9 18h5'/><circle cx='16' cy='18' r='2'/>","tram":"<rect width='16' height='16' x='4' y='3' rx='2'/><path d='M4 11h16'/><path d='M12 3v8'/><path d='m8 19-2 3'/><path d='m18 22-2-3'/><path d='M8 15h.01'/><path d='M16 15h.01'/>","car":"<path d='M19 17h2c.6 0 1-.4 1-1v-3c0-.9-.7-1.7-1.5-1.9C18.7 10.6 16 10 16 10s-1.3-1.4-2.2-2.3c-.5-.4-1.1-.7-1.8-.7H5c-.6 0-1.1.4-1.4.9l-1.4 2.9A3.7 3.7 0 0 0 2 12v4c0 .6.4 1 1 1h2'/><circle cx='7' cy='17' r='2'/><path d='M9 17h6'/><circle cx='17' cy='17' r='2'/>","bed.double":"<path d='M2 20v-8a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2v8'/><path d='M4 10V6a2 2 0 0 1 2-2h12a2 2 0 0 1 2 2v4'/><path d='M12 4v6'/><path d='M2 18h20'/>","hammer":"<path d='m15 12-8.373 8.373a1 1 0 1 1-3-3L12 9'/><path d='m18 15 4-4'/><path d='m21.5 11.5-1.914-1.914A2 2 0 0 1 19 8.172V7l-2.26-2.26a6 6 0 0 0-4.202-1.756L9 2.96l.92.82A6.18 6.18 0 0 1 12 8.4V10l2 2h1.172a2 2 0 0 1 1.414.586L18.5 14.5'/>","checkmark.circle.fill":"<circle cx='12' cy='12' r='10'/><path d='m9 12 2 2 4-4'/>","xmark.circle.fill":"<circle cx='12' cy='12' r='10'/><path d='m15 9-6 6'/><path d='m9 9 6 6'/>","stop.circle":"<circle cx='12' cy='12' r='10'/><rect x='9' y='9' width='6' height='6' rx='1'/>","questionmark.circle":"<circle cx='12' cy='12' r='10'/><path d='M9.09 9a3 3 0 0 1 5.83 1c0 2-3 3-3 3'/><path d='M12 17h.01'/>","arrow.up.circle":"<circle cx='12' cy='12' r='10'/><path d='m16 12-4-4-4 4'/><path d='M12 16V8'/>","arrow.down.circle":"<circle cx='12' cy='12' r='10'/><path d='M12 8v8'/><path d='m8 12 4 4 4-4'/>","arrow.left.arrow.right":"<path d='M8 3 4 7l4 4'/><path d='M4 7h16'/><path d='m16 21 4-4-4-4'/><path d='M20 17H4'/>","pin.fill":"<path d='M12 17v5'/><path d='M9 10.76a2 2 0 0 1-1.11 1.79l-1.78.9A2 2 0 0 0 5 15.24V16a1 1 0 0 0 1 1h12a1 1 0 0 0 1-1v-.76a2 2 0 0 0-1.11-1.79l-1.78-.9A2 2 0 0 1 15 10.76V7a1 1 0 0 1 1-1 2 2 0 0 0 0-4H8a2 2 0 0 0 0 4 1 1 0 0 1 1 1z'/>","lock.fill":"<rect width='18' height='11' x='3' y='11' rx='2' ry='2'/><path d='M7 11V7a5 5 0 0 1 10 0v4'/>","arrow.clockwise":"<path d='M3 12a9 9 0 0 1 9-9 9.75 9.75 0 0 1 6.74 2.74L21 8'/><path d='M21 3v5h-5'/><path d='M21 12a9 9 0 0 1-9 9 9.75 9.75 0 0 1-6.74-2.74L3 16'/><path d='M8 16H3v5'/>","server.rack":"<rect width='20' height='8' x='2' y='2' rx='2' ry='2'/><rect width='20' height='8' x='2' y='14' rx='2' ry='2'/><path d='M6 6h.01'/><path d='M6 18h.01'/>","play.fill":"<polygon points='6 3 20 12 6 21 6 3'/>","sparkles":"<path d='M9.937 15.5A2 2 0 0 0 8.5 14.063l-6.135-1.582a.5.5 0 0 1 0-.962L8.5 9.936A2 2 0 0 0 9.937 8.5l1.582-6.135a.5.5 0 0 1 .963 0L14.063 8.5A2 2 0 0 0 15.5 9.937l6.135 1.581a.5.5 0 0 1 0 .964L15.5 14.063a2 2 0 0 0-1.437 1.437l-1.582 6.135a.5.5 0 0 1-.963 0z'/>","person.2":"<path d='M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2'/><circle cx='9' cy='7' r='4'/><path d='M22 21v-2a4 4 0 0 0-3-3.87'/><path d='M16 3.13a4 4 0 0 1 0 7.75'/>","creditcard":"<rect width='20' height='14' x='2' y='5' rx='2'/><path d='M2 10h20'/>","square.grid.2x2":"<rect width='7' height='7' x='3' y='3' rx='1'/><rect width='7' height='7' x='14' y='3' rx='1'/><rect width='7' height='7' x='14' y='14' rx='1'/><rect width='7' height='7' x='3' y='14' rx='1'/>","rectangle.3.group":"<rect width='7' height='7' x='3' y='3' rx='1'/><rect width='7' height='7' x='14' y='3' rx='1'/><rect width='7' height='7' x='14' y='14' rx='1'/><rect width='7' height='7' x='3' y='14' rx='1'/>","checkmark.seal":"<path d='M3.85 8.62a4 4 0 0 1 4.78-4.77 4 4 0 0 1 6.74 0 4 4 0 0 1 4.78 4.78 4 4 0 0 1 0 6.74 4 4 0 0 1-4.77 4.78 4 4 0 0 1-6.75 0 4 4 0 0 1-4.78-4.77 4 4 0 0 1 0-6.76Z'/><path d='m9 12 2 2 4-4'/>","square.stack.3d.up":"<path d='M12.83 2.18a2 2 0 0 0-1.66 0L2.6 6.08a1 1 0 0 0 0 1.83l8.58 3.91a2 2 0 0 0 1.66 0l8.58-3.9a1 1 0 0 0 0-1.83Z'/><path d='m22 17.65-9.17 4.16a2 2 0 0 1-1.66 0L2 17.65'/><path d='m22 12.65-9.17 4.16a2 2 0 0 1-1.66 0L2 12.65'/>","tray":"<path d='M22 12h-6l-2 3h-4l-2-3H2'/><path d='M5.45 5.11 2 12v6a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-6l-3.45-6.89A2 2 0 0 0 16.76 4H7.24a2 2 0 0 0-1.79 1.11z'/>","fork.knife":"<path d='M3 2v7c0 1.1.9 2 2 2h4a2 2 0 0 0 2-2V2'/><path d='M7 2v20'/><path d='M21 15V2a5 5 0 0 0-5 5v6c0 1.1.9 2 2 2h3Zm0 0v7'/>","bag.fill":"<path d='M6 2 3 6v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2V6l-3-4Z'/><path d='M3 6h18'/><path d='M16 10a4 4 0 0 1-8 0'/>","tag.fill":"<path d='M12.586 2.586A2 2 0 0 0 11.172 2H4a2 2 0 0 0-2 2v7.172a2 2 0 0 0 .586 1.414l8.704 8.704a2.426 2.426 0 0 0 3.42 0l6.58-6.58a2.426 2.426 0 0 0 0-3.42z'/><circle cx='7.5' cy='7.5' r='.5' fill='currentColor'/>","flame.fill":"<path d='M8.5 14.5A2.5 2.5 0 0 0 11 12c0-1.38-.5-2-1-3-1.072-2.143-.224-4.054 2-6 .5 2.5 2 4.9 4 6.5 2 1.6 3 3.5 3 5.5a7 7 0 1 1-14 0c0-1.153.433-2.294 1-3a2.5 2.5 0 0 0 2.5 2.5z'/>","hand.thumbsup.fill":"<path d='M7 10v12'/><path d='M15 5.88 14 10h5.83a2 2 0 0 1 1.92 2.56l-2.33 8A2 2 0 0 1 17.5 22H4a2 2 0 0 1-2-2v-8a2 2 0 0 1 2-2h2.76a2 2 0 0 0 1.79-1.11L12 2a3.13 3.13 0 0 1 3 3.88Z'/>"};
    const viewPalette=["#4C9DFF","#34C759","#FFCC00","#AF52DE","#5AC8FA","#FF9F0A","#FF6482","#8E8E93"],viewToneColors={positive:"#34C759",negative:"#FF6B6B",warning:"#FFB340",accent:"#4C9DFF",neutral:"#8E8E93"};
    const viewActionKinds=new Set(["open","runTask","refresh","openRecord","ask"]),cardTabState=new Map();
    const cardActionIcons={directions:"directions",call:"phone",website:"globe",open:"arrow.up.right"};
    function cdEl(tag,cls,text){const node=document.createElement(tag);if(cls)node.className=cls;if(text!=null)node.textContent=String(text);return node}
    function cardIcon(symbol,glyph,cls){const key=cardIcons[symbol]?symbol:null;if(!key&&!glyph)return null;
      const tint=!key?"glyph":key==="sun.max.fill"?"sun":key==="moon.stars.fill"?"moon":/rain|drizzle|snow|sleet|hail|bolt/.test(key)?"wet":/^cloud/.test(key)?"cloud":key==="star.fill"?"star":"";
      const node=cdEl("span",`cd-icon ${cls||""} ${tint}`);node.setAttribute("aria-hidden","true");
      if(!key){node.textContent=glyph;return node}
      const svg=document.createElementNS("http://www.w3.org/2000/svg","svg");for(const [name,value] of [["viewBox","0 0 24 24"],["fill","none"],["stroke","currentColor"],["stroke-width","2"],["stroke-linecap","round"],["stroke-linejoin","round"]])svg.setAttribute(name,value);
      svg.innerHTML=cardIcons[key];node.append(svg);return node}
    function cardURL(url){return typeof url==="string"&&/^(https?:\\/\\/|tel:)/i.test(url)?url:null}
    function cardNum(value){return Number.isFinite(Number(value))?Number(value):null}
    function appendCards(parent,cards,messageID,ctx){let stack=null;
      for(const card of cards){if(!card||typeof card!=="object"||!Array.isArray(card.blocks))continue;
        if(card.style==="link"){const node=linkCardNode(card);if(!node)continue;if(!stack){stack=cdEl("div","link-card-stack");parent.append(stack)}stack.append(node);continue}
        stack=null;parent.append(panelCardNode(card,`${messageID||""}:${card.id||""}`,ctx))}}
    function linkCardNode(card){const url=cardURL(card.action?.url);if(!url||/^tel:/i.test(url))return null;
      const image=card.blocks.find(b=>b?.type==="image"&&b.imageID),header=card.blocks.find(b=>b?.type==="header")||{};
      const link=cdEl("a",`link-card${image?"":" compact"}`);link.href=url;link.target="_blank";link.rel="noopener noreferrer";
      const domain=header.subtitle||url;link.setAttribute("aria-label",`${card.accessibilityLabel||header.title||domain}, opens web page`);
      if(image){const hero=cdEl("div","link-card-hero"),img=cdEl("img");img.alt="";img.decoding="async";hero.append(img);link.append(hero);loadLinkPreviewImage(image.imageID,img)}
      else{const icon=cardIcon(header.symbol||"link",null,"link-card-icon");if(icon)link.append(icon)}
      const body=cdEl("div","link-card-body"),line=cdEl("div","link-card-domain");
      if(header.subtitleImageID){const fav=cdEl("img","link-card-favicon");fav.alt="";fav.decoding="async";fav.hidden=true;fav.onload=()=>{fav.hidden=false};line.append(fav);loadLinkPreviewImage(header.subtitleImageID,fav)}
      line.append(cdEl("span","",domain));body.append(cdEl("div","link-card-title",header.title||domain),line);link.append(body);return link}
    function panelCardNode(card,key,ctx){const wrap=cdEl("section","cd-card");wrap.setAttribute("aria-label",card.accessibilityLabel||card.blocks.find(b=>b?.type==="header")?.title||"Card");const blocks=card.blocks.slice(0,48);let drew=0;
      for(let i=0;i<blocks.length;i++){const block=blocks[i];if(!block||typeof block!=="object")continue;
        // Tabs own the next `count` blocks each; only the selected tab's show (docs/views.md).
        if(block.type==="tabs"){const next=tabsNode(block,blocks,i,`${key}:tabs:${i}`,key,ctx);if(next.node){wrap.append(...next.node);drew++}i=next.end-1;continue}
        if(block.type==="map"){const next=blocks[i+1],legend=next?.type==="list"&&next.mapLinked?next:null;if(legend)i++;const node=mapBlockNode(block,legend,key);if(node){wrap.append(node);wrap.classList.add("has-map");drew++}continue}
        const node=cardBlockNode(block,`${key}:${i}`,ctx);if(node){wrap.append(node);drew++}}
      if(!drew)wrap.append(cdEl("div","cd-fallback",card.fallbackText||""));
      const source=card.source||{},updated=source.updatedAt?new Date(source.updatedAt):null,dated=updated&&!Number.isNaN(updated.getTime());
      if(source.attribution||dated||card.updating){const foot=cdEl("div","cd-foot");
        if(dated||card.updating)foot.append(cdEl("span","",[dated?`Updated ${updated.toLocaleTimeString([],{hour:"numeric",minute:"2-digit"})}`:"",card.updating?"Updating…":""].filter(Boolean).join(" · ")));
        if(source.attribution){const url=cardURL(source.url);const attr=cdEl(url?"a":"span","cd-attr",source.attribution);if(url){attr.href=url;attr.target="_blank";attr.rel="noopener noreferrer"}foot.append(attr)}
        wrap.append(foot)}
      return wrap}
    function tabsNode(block,blocks,start,tabKey,key,ctx){const tabs=(Array.isArray(block.tabs)?block.tabs:[]).filter(tab=>tab&&tab.title).slice(0,6);let next=start+1;
      if(!tabs.length)return {node:null,end:next};const chosen=Math.min(cardTabState.get(tabKey)||0,tabs.length-1),bar=cdEl("div","cd-tabs"),panels=[];
      bar.setAttribute("role","tablist");bar.setAttribute("aria-label",block.accessibilityLabel||"Sections");
      const select=(index,focus)=>{cardTabState.set(tabKey,index);Array.from(bar.children).forEach((tab,n)=>{tab.setAttribute("aria-selected",String(n===index));tab.tabIndex=n===index?0:-1});panels.forEach((panel,n)=>{panel.hidden=n!==index});if(focus)bar.children[index].focus()};
      tabs.forEach((tab,index)=>{const count=Math.max(0,Math.min(Math.floor(Number(tab.count)||0),blocks.length-next)),panel=cdEl("div","cd-tabpanel"),id=`cdtab-${tabKey.replace(/[^A-Za-z0-9]/g,"")}-${index}`;
        for(let j=next;j<next+count;j++){const child=blocks[j];if(child&&typeof child==="object"&&child.type!=="tabs"){const node=cardBlockNode(child,`${key}:${j}`,ctx);if(node)panel.append(node)}}
        next+=count;panel.id=id;panel.setAttribute("role","tabpanel");panel.setAttribute("aria-label",tab.title);panel.hidden=index!==chosen;
        const button=cdEl("button","cd-tab",tab.title);button.type="button";button.setAttribute("role","tab");button.setAttribute("aria-controls",id);button.setAttribute("aria-selected",String(index===chosen));button.tabIndex=index===chosen?0:-1;
        button.onclick=()=>select(index);button.onkeydown=event=>{const step=event.key==="ArrowRight"?1:event.key==="ArrowLeft"?-1:0;if(step){event.preventDefault();select((index+step+tabs.length)%tabs.length,true)}};
        bar.append(button);panels.push(panel)});
      return {node:[bar,...panels],end:next}}
    function cardBlockTitle(node,title){if(!title)return node;const wrap=cdEl("div","cd-titled");wrap.append(cdEl("div","cd-block-title",title),node);return wrap}
    function lineChartNode(b){const items=(Array.isArray(b.items)?b.items:[]).slice(0,60).filter(item=>cardNum(item.high)!==null);if(!items.length)return null;
      const values=items.map(item=>cardNum(item.high)),min=Math.min(cardNum(b.min)??Math.min(...values),...values),max=Math.max(cardNum(b.max)??Math.max(...values),...values),span=Math.max(1e-9,max-min),w=300,h=110,pad=6;
      const x=n=>items.length===1?w/2:pad+n*(w-2*pad)/(items.length-1),y=v=>h-pad-(v-min)/span*(h-2*pad),ns="http://www.w3.org/2000/svg",svg=document.createElementNS(ns,"svg");
      svg.setAttribute("viewBox",`0 0 ${w} ${h}`);svg.setAttribute("aria-hidden","true");const line=document.createElementNS(ns,"polyline");
      for(const [name,value] of [["points",items.map((item,n)=>`${x(n)},${y(cardNum(item.high))}`).join(" ")],["fill","none"],["stroke","#4C9DFF"],["stroke-width","2"],["stroke-linejoin","round"],["stroke-linecap","round"]])line.setAttribute(name,value);svg.append(line);
      items.forEach((item,n)=>{const dot=document.createElementNS(ns,"circle");dot.setAttribute("cx",String(x(n)));dot.setAttribute("cy",String(y(cardNum(item.high))));dot.setAttribute("r","2.6");dot.setAttribute("fill","#4C9DFF");svg.append(dot)});
      const node=cdEl("div","cd-line-chart"),scale=cdEl("div","cd-scale"),axis=cdEl("div","cd-axis"),picks=items.length>2?[0,Math.floor((items.length-1)/2),items.length-1]:items.map((_,n)=>n);
      scale.setAttribute("aria-hidden","true");scale.append(cdEl("span","",max.toLocaleString()),cdEl("span","",min.toLocaleString()));axis.setAttribute("aria-hidden","true");for(const n of picks)axis.append(cdEl("span","",items[n].label||""));
      const list=cdEl("ul","sr-only");list.setAttribute("aria-label",b.title||b.accessibilityLabel||"Line chart");for(const item of items)list.append(cdEl("li","",item.accessibilityLabel||[item.label,item.highText].filter(Boolean).join(", ")));
      node.append(scale,svg,axis,list);return cardBlockTitle(node,b.title)}
    function pieChartNode(b){const items=(Array.isArray(b.items)?b.items:[]).slice(0,8).filter(item=>(cardNum(item.high)||0)>0);if(!items.length)return null;
      const total=items.reduce((sum,item)=>sum+cardNum(item.high),0),ns="http://www.w3.org/2000/svg",svg=document.createElementNS(ns,"svg"),legend=cdEl("ul","cd-legend"),node=cdEl("div","cd-pie");let offset=0;
      svg.setAttribute("viewBox","0 0 42 42");svg.setAttribute("aria-hidden","true");legend.setAttribute("aria-label",b.title||b.accessibilityLabel||"Pie chart");
      items.forEach((item,n)=>{const share=cardNum(item.high)/total*100,color=viewToneColors[item.tone]||viewPalette[n%viewPalette.length],arc=document.createElementNS(ns,"circle"),percent=Math.round(share);
        for(const [name,value] of [["cx","21"],["cy","21"],["r","15.9155"],["fill","none"],["stroke",color],["stroke-width","6"],["stroke-dasharray",`${share} ${100-share}`],["stroke-dashoffset",String(25-offset)]])arc.setAttribute(name,value);svg.append(arc);offset+=share;
        const row=cdEl("li"),swatch=cdEl("span","cd-swatch");swatch.style.background=color;swatch.setAttribute("aria-hidden","true");
        row.append(swatch,cdEl("span","",item.label||""),cdEl("span","",item.highText||""),cdEl("span","pct",`${percent}%`));row.setAttribute("aria-label",item.accessibilityLabel||`${item.label}, ${item.highText}, ${percent} percent`);legend.append(row)});
      node.append(svg,legend);return cardBlockTitle(node,b.title)}
    function cardBlockNode(b,key,ctx){switch(b.type){
      case "header":{const head=cdEl("div","cd-head"),info=cdEl("div","cd-info");const lead=cardIcon(b.symbol,null,`cd-lead ${b.tone||""}`);if(lead)head.append(lead);
        info.append(cdEl("div","cd-title",b.title||""));
        if(b.subtitle){const sub=cdEl("div","cd-sub"),icon=cardIcon(b.subtitleSymbol,null,"cd-sub-icon");if(icon)sub.append(icon);sub.append(document.createTextNode(b.subtitle));info.append(sub)}
        (Array.isArray(b.lines)?b.lines:[]).forEach((line,index)=>info.append(cdEl("div",index?"cd-line":"cd-line first",line)));head.append(info);
        if(b.stat?.value){const stat=cdEl("div","cd-stat");stat.setAttribute("role","img");stat.setAttribute("aria-label",b.stat.accessibilityLabel||b.stat.value);
          const icon=cardIcon(b.stat.symbol,null,"cd-stat-icon");if(icon)stat.append(icon);stat.append(cdEl("span","cd-stat-value",b.stat.value));head.append(stat)}
        return head}
      case "stat":{const node=cdEl("div","cd-statblock");if(b.label)node.append(cdEl("div","cd-stat-label",b.label));const row=cdEl("div","cd-stat-row"),icon=cardIcon(b.symbol,null,"cd-stat-icon");
        if(icon)row.append(icon);row.append(cdEl("span","cd-stat-value",b.value||""));node.append(row);if(b.detail)node.append(cdEl("div","cd-line",b.detail));
        if(b.accessibilityLabel){node.setAttribute("role","group");node.setAttribute("aria-label",b.accessibilityLabel)}return node}
      case "keyValue":{const rows=(Array.isArray(b.rows)?b.rows:[]).slice(0,20);if(!rows.length)return null;const node=cdEl("div","cd-kv");node.setAttribute("role","list");
        for(const row of rows){const item=cdEl("div","cd-kv-row");item.setAttribute("role","listitem");item.setAttribute("aria-label",`${row.key}: ${row.value}`);item.append(cdEl("span","cd-kv-key",row.key),cdEl("span","cd-kv-value",row.value));node.append(item)}return node}
      case "strip":{const items=(Array.isArray(b.items)?b.items:[]).slice(0,24);if(!items.length)return null;const node=cdEl("div","cd-strip");node.setAttribute("role","list");node.setAttribute("aria-label",b.accessibilityLabel||"Strip");
        for(const item of items){const cell=cdEl("div","cd-strip-item");cell.setAttribute("role","listitem");cell.setAttribute("aria-label",item.accessibilityLabel||[item.label,item.value,item.note].filter(Boolean).join(", "));
          cell.append(cdEl("span","cd-strip-label",item.label||""),cardIcon(item.symbol,item.glyph,"cd-strip-icon")||cdEl("span","cd-strip-icon"),cdEl("span","cd-note accent",item.note||""),cdEl("span","cd-strip-value",item.value||""));node.append(cell)}return node}
      case "chart":{if(b.kind==="line")return lineChartNode(b);if(b.kind==="pie")return pieChartNode(b);
        const items=(Array.isArray(b.items)?b.items:[]).slice(0,24);if(!items.length)return null;const node=cdEl("div","cd-chart");node.setAttribute("role","list");node.setAttribute("aria-label",b.accessibilityLabel||"Chart");
        const lows=items.map(item=>cardNum(item.low)).filter(v=>v!==null),highs=items.map(item=>cardNum(item.high)).filter(v=>v!==null);
        const min=cardNum(b.min)??Math.min(...lows,...highs),max=cardNum(b.max)??Math.max(...highs),span=Math.max(1e-9,max-min);
        for(const item of items){const row=cdEl("div","cd-chart-row");row.setAttribute("role","listitem");row.setAttribute("aria-label",item.accessibilityLabel||[item.label,item.lowText,item.highText].filter(Boolean).join(", "));
          const low=cardNum(item.low)??min,high=cardNum(item.high)??low,bar=cdEl("span","cd-bar"),fill=cdEl("span");bar.setAttribute("aria-hidden","true");
          const left=Math.min(100,Math.max(0,(low-min)/span*100));fill.style.left=`${left}%`;fill.style.width=`${Math.min(100-left,Math.max(4,(high-low)/span*100))}%`;bar.append(fill);
          row.append(cdEl("span","cd-chart-label",item.label||""),cardIcon(item.symbol,item.glyph,"cd-chart-icon")||cdEl("span","cd-chart-icon"),cdEl("span","cd-note accent",item.note||""),cdEl("span","cd-chart-low",item.lowText||""),bar,cdEl("span","cd-chart-high",item.highText||""));node.append(row)}return cardBlockTitle(node,b.title)}
      case "list":{const items=(Array.isArray(b.items)?b.items:[]).slice(0,24);if(!items.length)return null;const node=cdEl("div","cd-list");
        // A collapsed list (a build card's Earlier steps) opens from its title; the page remembers it while it's open.
        if(b.collapsed===true&&b.title&&key){const openKey=`list:${key}`,open=expanded.has(openKey),toggle=cdEl("button","cd-list-toggle"),rows=cdEl("div","cd-list-rows");
          toggle.type="button";toggle.setAttribute("aria-expanded",String(open));toggle.append(cdEl("span","cd-chevron","›"),cdEl("span","cd-list-head-text",b.title));
          if(b.subtitle)toggle.append(cdEl("span",`cd-list-sum ${b.tone||""}`.trim(),b.subtitle));rows.setAttribute("role","list");rows.setAttribute("aria-label",b.title);rows.hidden=!open;
          for(const item of items)rows.append(cardItemNode(item,"cd-item"));
          toggle.onclick=()=>{const opening=rows.hidden;rows.hidden=!opening;toggle.setAttribute("aria-expanded",String(opening));if(opening)expanded.add(openKey);else expanded.delete(openKey)};
          node.append(toggle,rows);return node}
        node.setAttribute("role","list");
        if(b.title)node.append(cdEl("div","cd-list-head",b.title));for(const item of items)node.append(cardItemNode(item,"cd-item"));return node}
      case "badges":{const badges=Array.isArray(b.badges)?b.badges:[];if(!badges.length)return null;const node=cdEl("div","cd-badges padded");for(const badge of badges)node.append(cardBadgeNode(badge));return node}
      case "notice":{const node=cdEl("div",`cd-notice ${b.tone||""}`),title=cdEl("div","cd-notice-title"),icon=cardIcon(b.symbol,null,"cd-notice-icon");if(icon)title.append(icon);title.append(document.createTextNode(b.title||""));node.append(title);if(b.text)node.append(cdEl("div","cd-line",b.text));return node}
      case "progress":return b.label||b.startedAt?progressBlockNode(b):null;
      case "section":{if(!b.title)return null;const node=cdEl("div","cd-section"),title=cdEl("div","cd-section-title"),icon=cardIcon(b.symbol,null,"cd-section-icon");title.setAttribute("role","heading");title.setAttribute("aria-level","3");
        if(icon)title.append(icon);title.append(document.createTextNode(b.title));node.append(title);if(b.subtitle)node.append(cdEl("div","cd-section-sub",b.subtitle));return node}
      case "table":{const columns=(Array.isArray(b.columns)?b.columns:[]).slice(0,6),rows=(Array.isArray(b.tableRows)?b.tableRows:[]).slice(0,50);if(!columns.length||!rows.length)return null;
        const wrap=cdEl("div","cd-table-wrap"),table=cdEl("table","cd-table"),head=cdEl("thead"),headRow=cdEl("tr"),body=cdEl("tbody"),align=column=>column?.align==="trailing"?"trailing":column?.align==="center"?"center":"";
        for(const column of columns){const cell=cdEl("th",align(column),column.title||"");cell.scope="col";headRow.append(cell)}head.append(headRow);
        for(const row of rows){const line=cdEl("tr"),cells=Array.isArray(row.cells)?row.cells:[];
          columns.forEach((column,c)=>{const value=cells[c]||{},cell=cdEl(c===0?"th":"td",[align(column),value.tone?`cd-tone-${value.tone}`:""].filter(Boolean).join(" "),value.text??"");if(c===0)cell.scope="row";line.append(cell)});body.append(line)}
        table.append(head,body);wrap.append(table);wrap.tabIndex=0;wrap.setAttribute("role","region");wrap.setAttribute("aria-label",b.title||b.accessibilityLabel||"Table");return cardBlockTitle(wrap,b.title)}
      case "actions":{if(!ctx?.viewID)return null;const buttons=(Array.isArray(b.buttons)?b.buttons:[]).filter(button=>button&&viewActionKinds.has(button.kind)&&button.id&&button.label).slice(0,6);if(!buttons.length)return null;
        const node=cdEl("div","cd-actions");for(const button of buttons){const control=cdEl("button",`cd-action${button.style==="prominent"?" prominent":""}`),icon=cardIcon(button.symbol,null,"");if(icon)control.append(icon);control.append(document.createTextNode(button.label));
          control.type="button";control.onclick=()=>confirmViewAction(ctx.viewID,button,control);node.append(control)}return node}
      case "image":{if(!b.imageID)return null;const hero=cdEl("div","link-card-hero"),img=cdEl("img");img.alt=b.accessibilityLabel||"";img.decoding="async";hero.append(img);loadLinkPreviewImage(b.imageID,img);return hero}
      case "imageCompare":return imageCompareBlock(b)
      default:return null}}
    // A progress block (build cards): one shared timer ticks every running block's elapsed time.
    const liveProgress=new Set();let progressTimer=null;
    function cardClock(seconds){const t=Math.max(0,Math.floor(seconds)),h=Math.floor(t/3600),m=Math.floor(t%3600/60),sec=String(t%60).padStart(2,"0");return h?`${h}:${String(m).padStart(2,"0")}:${sec}`:`${m}:${sec}`}
    function progressState(b,now){const started=Date.parse(b.startedAt||""),finished=Date.parse(b.finishedAt||""),running=b.status==="running"&&Number.isNaN(finished);
      const end=running?now:finished,seconds=!Number.isNaN(started)&&!Number.isNaN(end)?Math.max(0,(end-started)/1000):null,expected=cardNum(b.expectedSeconds),step=cardNum(b.fraction);
      const state={running,label:b.label||(running?"Running":"Done"),elapsed:seconds===null?"":cardClock(seconds),fraction:null,remaining:"",showsBar:running||(b.status!=="ended"&&!Number.isNaN(finished))};
      if(running){if(step!==null)state.fraction=Math.min(1,Math.max(0,step));else if(expected>0&&seconds!==null&&seconds<expected)state.fraction=seconds/expected;
        if(expected>0&&seconds!==null)state.remaining=seconds<expected?`About ${cardClock(expected-seconds)} left`:"Longer than usual"}else state.fraction=1;
      state.spoken=[state.label,seconds===null?"":`${running?"running for":"took"} ${cardClock(seconds)}`,state.remaining,b.detail||""].filter(Boolean).join(", ");return state}
    function progressBlockNode(b){const node=cdEl("div",`cd-progress ${b.tone||""}`);node.setAttribute("role","group");
      const top=cdEl("div","cd-progress-top"),time=cdEl("span","cd-progress-time"),bar=cdEl("div","cd-progress-bar"),fill=cdEl("span"),foot=cdEl("div","cd-progress-foot"),left=cdEl("span","cd-progress-left");
      top.append(cdEl("span","cd-progress-label",b.label||""),time);bar.setAttribute("aria-hidden","true");bar.append(fill);foot.append(cdEl("span","",b.detail||""),left);node.append(top,bar,foot);
      const draw=()=>{const state=progressState(b,Date.now());time.textContent=state.elapsed;bar.hidden=!state.showsBar;bar.classList.toggle("indeterminate",state.fraction===null);
        fill.style.width=state.fraction===null?"":`${Math.max(2,state.fraction*100)}%`;left.textContent=state.remaining;foot.hidden=!b.detail&&!state.remaining;node.setAttribute("aria-label",state.spoken);return state.running};
      if(draw()){node._tick=draw;liveProgress.add(node);if(!progressTimer)progressTimer=setInterval(()=>{for(const live of liveProgress){if(!live.isConnected||!live._tick())liveProgress.delete(live)}if(!liveProgress.size){clearInterval(progressTimer);progressTimer=null}},1000)}
      return node}
    function cardBadgeNode(badge){const pill=cdEl("span",`cd-badge ${badge?.tone||"neutral"}`),icon=cardIcon(badge?.symbol,null,"cd-badge-icon");if(icon)pill.append(icon);pill.append(document.createTextNode(badge?.text||""));return pill}
    // One row of a list; inside a map's legend it keeps the place list's look and selection.
    function cardItemNode(item,cls){const row=cdEl("div",cls);row.setAttribute("role","listitem");if(item.accessibilityLabel)row.setAttribute("aria-label",item.accessibilityLabel);
      const hasThumb=cls==="cd-item"&&typeof item.imageID==="string"&&/^[0-9a-f]{16,64}$/i.test(item.imageID);
      const target=hasThumb?cdEl("div","cd-item-body"):row;
      const top=cdEl("div","cd-item-top");const icon=(cls==="cd-item"&&!hasThumb)?cardIcon(item.symbol,item.glyph,"cd-item-icon"):null;if(icon)top.append(icon);
      top.append(cdEl("div",cls==="cd-item"?"cd-item-title":"place-item-name",item.title||item.label||""));if(item.trailing)top.append(cdEl("div","cd-item-trailing",item.trailing));target.append(top);
      const badges=Array.isArray(item.badges)?item.badges:[];if(item.subtitle||badges.length){const meta=cdEl("div",cls==="cd-item"?"cd-meta":"place-item-meta");if(item.subtitle)meta.append(cdEl("span","",item.subtitle));for(const badge of badges)meta.append(cardBadgeNode(badge));target.append(meta)}
      if(item.detail)target.append(cdEl("div",cls==="cd-item"?"cd-detail":"place-item-addr",item.detail));
      if(item.note)target.append(cdEl("div",`cd-note ${item.tone||"muted"}`,item.note));
      const actions=(Array.isArray(item.actions)?item.actions:[]).map(action=>({action,url:cardURL(action?.url)})).filter(entry=>entry.url);
      if(actions.length){const bar=cdEl("div","place-item-actions");for(const {action,url} of actions){const link=cdEl("a","place-action");link.href=url;if(!/^tel:/i.test(url)){link.target="_blank";link.rel="noopener noreferrer"}
        const actionIcon=cardIcon(cardActionIcons[action.kind]||"arrow.up.right",null,"cd-action-icon");if(actionIcon)link.append(actionIcon);link.append(document.createTextNode(action.label||"Open"));link.onclick=e=>e.stopPropagation();bar.append(link)}target.append(bar)}
      if(hasThumb){const media=cdEl("div","cd-item-media"),thumb=cdEl("div","cd-item-thumb"),img=cdEl("img");img.alt="";img.decoding="async";img.hidden=true;img.onload=()=>{img.hidden=false};thumb.append(img);media.append(thumb,target);row.append(media);loadLinkPreviewImage(item.imageID,img)}
      return row}
    // A map block with its legend list (pins and rows share ids), drawn from OpenStreetMap tiles the Mac proxies.
    function mapBlockNode(block,legend,key){const pins=(Array.isArray(block.pins)?block.pins:[]).filter(p=>p&&cardNum(p.latitude)!==null&&cardNum(p.longitude)!==null).slice(0,24);if(!pins.length)return null;
      const items=legend&&Array.isArray(legend.items)?legend.items.slice(0,24):[];let state=placeCardState.get(key);
      if(!state){const avgLat=pins.reduce((s,p)=>s+p.latitude,0)/pins.length,avgLon=pins.reduce((s,p)=>s+p.longitude,0)/pins.length;
        state={lat:avgLat,lon:avgLon,zoom:initialPlaceZoom(pins),selectedID:pins[0].id,fitKey:"",moved:false};placeCardState.set(key,state)}
      const wrap=cdEl("div","place-card");wrap.setAttribute("role","group");wrap.setAttribute("aria-label",block.accessibilityLabel||"Map");
      const viewport=cdEl("div","place-map-viewport"),tileBox=cdEl("div","place-map-tiles"),pinBox=cdEl("div","place-map-pins");viewport.append(tileBox,pinBox);
      const list=cdEl("div","place-list");list.setAttribute("role","list");if(legend?.title)list.append(cdEl("div","place-list-head",legend.title));
      const rowNodes=new Map(),pinNodes=new Map();
      // The part of the map no overlay covers, as insets that include room for half a pin.
      const freeArea=()=>{const vp=viewport.getBoundingClientRect(),lr=list.getBoundingClientRect();let halfW=0,halfH=0;for(const pin of pinNodes.values()){halfW=Math.max(halfW,pin.offsetWidth/2);halfH=Math.max(halfH,pin.offsetHeight/2)}
        const overlaid=items.length&&lr.width>0&&lr.top<vp.bottom&&lr.bottom>vp.top&&lr.left<vp.right;
        return{left:(overlaid?lr.right-vp.left+8:10)+halfW,right:12+halfW,top:10+halfH,bottom:30+halfH}};
      // Centre a world-pixel point (at zoom z) in the free area.
      const centreIn=(area,width,height,x,y,z)=>{const cx=x-((area.left+width-area.right)/2-width/2),cy=y-((area.top+height-area.bottom)/2-height/2);state.lon=worldXToLon(cx,z);state.lat=worldYToLat(cy,z);state.zoom=z};
      const fitPins=(width,height)=>{const area=freeArea(),w=Math.max(40,width-area.left-area.right),h=Math.max(40,height-area.top-area.bottom);let z=pins.length>1?16:14;
        for(;z>3;z--){const xs=pins.map(p=>lonToWorldX(p.longitude,z)),ys=pins.map(p=>latToWorldY(p.latitude,z));if(Math.max(...xs)-Math.min(...xs)<=w&&Math.max(...ys)-Math.min(...ys)<=h)break}
        const xs=pins.map(p=>lonToWorldX(p.longitude,z)),ys=pins.map(p=>latToWorldY(p.latitude,z));centreIn(area,width,height,(Math.min(...xs)+Math.max(...xs))/2,(Math.min(...ys)+Math.max(...ys))/2,z)};
      const focusPin=p=>{if(!p)return;state.selectedID=p.id;state.moved=true;const width=viewport.clientWidth||680,height=viewport.clientHeight||390;centreIn(freeArea(),width,height,lonToWorldX(p.longitude,state.zoom),latToWorldY(p.latitude,state.zoom),state.zoom);drawMap()};
      const drawMap=()=>{wrap.classList.toggle("stacked",wrap.clientWidth>0&&wrap.clientWidth<640);wrap.classList.toggle("no-legend",!items.length);
        const width=viewport.clientWidth||680,height=viewport.clientHeight||390,fitKey=`${width}x${height}`;if(!state.moved&&viewport.clientWidth&&state.fitKey!==fitKey){state.fitKey=fitKey;fitPins(width,height)}
        const z=state.zoom,maxTile=Math.pow(2,z),centerX=lonToWorldX(state.lon,z),centerY=latToWorldY(state.lat,z);
        const startTileX=Math.floor((centerX-width/2)/256),endTileX=Math.floor((centerX+width/2)/256),startTileY=Math.floor((centerY-height/2)/256),endTileY=Math.floor((centerY+height/2)/256);
        tileBox.replaceChildren();
        for(let tx=startTileX;tx<=endTileX;tx++){for(let ty=startTileY;ty<=endTileY;ty++){if(ty<0||ty>=maxTile)continue;const normX=((tx%maxTile)+maxTile)%maxTile,img=document.createElement("img");
          img.className="place-map-tile";img.alt="";img.style.left=`${Math.round(tx*256-centerX+width/2)}px`;img.style.top=`${Math.round(ty*256-centerY+height/2)}px`;tileBox.append(img);loadMapTile(z,normX,ty,img)}}
        const laid=[];
        for(const p of pins){const pin=pinNodes.get(p.id);if(!pin)continue;const px=lonToWorldX(p.longitude,z)-centerX+width/2,py=latToWorldY(p.latitude,z)-centerY+height/2;
          pin.style.left=`${Math.round(px)}px`;pin.style.top=`${Math.round(py)}px`;pin.classList.toggle("selected",p.id===state.selectedID);laid.push({pin,x:px,y:py,w:pin.offsetWidth,h:pin.offsetHeight})}
        // Close pins: move later pins to the nearest free spot so every name stays readable (PlaceMapFit.labelOffsets).
        const placed=[];for(const item of laid){const step=item.h+2,moves=[];for(let row=-3;row<=3;row++)for(const shift of [0,-.5,.5,-1,1])moves.push([shift*(item.w+2),row*step]);
          moves.sort((a,b)=>(Math.abs(a[0])/item.w*2+Math.abs(a[1])/step)-(Math.abs(b[0])/item.w*2+Math.abs(b[1])/step));
          let best=[0,0],bestOverlap=Infinity;for(const [dx,dy] of moves){const r={l:item.x-item.w/2+dx-1,t:item.y-item.h/2+dy-1,r:item.x+item.w/2+dx+1,b:item.y+item.h/2+dy+1};
            if((dx||dy)&&(r.l<0||r.t<0||r.r>width||r.b>height))continue;let overlap=0;for(const o of placed){const w=Math.min(r.r,o.r)-Math.max(r.l,o.l),h=Math.min(r.b,o.b)-Math.max(r.t,o.t);if(w>0&&h>0)overlap+=w*h}
            if(overlap<bestOverlap){best=[dx,dy];bestOverlap=overlap}if(overlap===0)break}
          placed.push({l:item.x-item.w/2+best[0],t:item.y-item.h/2+best[1],r:item.x+item.w/2+best[0],b:item.y+item.h/2+best[1]});
          item.pin.style.transform=best[0]||best[1]?`translate(calc(-50% + ${best[0]}px),calc(-50% + ${best[1]}px))`:""}
        for(const [id,node] of rowNodes)node.classList.toggle("selected",id===state.selectedID)};
      for(const p of pins){const pin=cdEl("button","place-pin");pin.type="button";pin.setAttribute("aria-label",`Pin for ${p.title||"place"}`);
        const dot=cardIcon(p.symbol,p.glyph||"📍","place-pin-dot");dot.classList.remove("glyph");pin.append(dot,cdEl("span","place-pin-label",p.title||""));
        pin.onclick=event=>{event.stopPropagation();focusPin(p)};pinBox.append(pin);pinNodes.set(p.id,pin)}
      for(const item of items){const row=cardItemNode(item,"place-item"),pin=pins.find(p=>p.id===(item.pinID||item.id));
        if(pin){row.onclick=()=>focusPin(pin);rowNodes.set(pin.id,row)}list.append(row)}
      let dragStart=null;
      viewport.addEventListener("pointerdown",e=>{if(e.target.closest(".place-pin"))return;state.moved=true;dragStart={x:e.clientX,y:e.clientY,worldX:lonToWorldX(state.lon,state.zoom),worldY:latToWorldY(state.lat,state.zoom)};viewport.setPointerCapture(e.pointerId)});
      viewport.addEventListener("pointermove",e=>{if(!dragStart)return;const nx=dragStart.worldX-(e.clientX-dragStart.x),ny=dragStart.worldY-(e.clientY-dragStart.y);state.lon=worldXToLon(nx,state.zoom);state.lat=worldYToLat(ny,state.zoom);drawMap()});
      viewport.addEventListener("pointerup",()=>{dragStart=null});viewport.addEventListener("pointercancel",()=>{dragStart=null});
      const zoomCtrl=cdEl("div","place-zoom"),zoomIn=cdEl("button","","+"),zoomOut=cdEl("button","","−");
      zoomIn.type="button";zoomIn.setAttribute("aria-label","Zoom in");zoomIn.onclick=()=>{state.moved=true;state.zoom=Math.min(18,state.zoom+1);drawMap()};
      zoomOut.type="button";zoomOut.setAttribute("aria-label","Zoom out");zoomOut.onclick=()=>{state.moved=true;state.zoom=Math.max(3,state.zoom-1);drawMap()};
      zoomCtrl.append(zoomIn,zoomOut);
      const attr=cdEl("a","place-attr","© OpenStreetMap");attr.href="https://www.openstreetmap.org/copyright";attr.target="_blank";attr.rel="noopener noreferrer";
      wrap.append(viewport);if(items.length)wrap.append(list);wrap.append(zoomCtrl,attr);requestAnimationFrame(drawMap);
      // Refit when the card changes size (a rotated phone, a resized window) until the user moves the map.
      if(window.ResizeObserver){let last=0;new ResizeObserver(()=>{if(!wrap.isConnected||wrap.clientWidth===last)return;last=wrap.clientWidth;drawMap()}).observe(wrap)}
      return wrap}
    \(RemoteControlServer.webAppStreamingScript)\(RemoteControlServer.webAppReplyCheckpointScript)
    // Notes a reply wrote between tool calls (`work.noteBlocks` blocks) live in Inspector -> Activity; main chat shows the answer cleanly.
    function appendReplyText(row,message,text,settled,session,activityModel){const work=message.work,live=webLiveReplyID(session)===message.id;
      if(work&&work.noteBlocks>0&&!session.isLocalPrivate&&(live||work.hasAnswer)){const starts=replyBlockStarts(text),cut=work.noteBlocks<starts.length?starts[work.noteBlocks]:text.length,notes=text.slice(0,cut).replace(/\\s+$/,""),answer=text.slice(cut);
        if(notes&&(live||answer.trim())){if(activityModel&&activityModel.hasActivity){if(answer.trim())appendReplySegments(row,message,answer,[],session,work.noteBlocks,false,countReplyCheckpoints(notes));else if(live){const noteStarts=replyBlockStarts(notes),latest=latestWebNote(notes,noteStarts.at(-1)??0);if(latest){const p=document.createElement("p");p.className="muted";p.textContent=latest;row.append(p)}}return}
          const details=remember(document.createElement("details"),`notes:${message.id}`),summary=document.createElement("summary"),label=document.createElement("span"),body=document.createElement("div");details.className="disclosure work-notes";body.className="disclosure-body work-notes-body";
          const steps=`${work.steps} ${work.steps===1?"step":"steps"}`,count=Math.max(1,work.notes);summary.append(statusIcon(live?"running":"succeeded"));label.textContent=live?`Working · ${steps}`:`${count} ${count===1?"note":"notes"} · ${steps}`;summary.append(label);
          if(live){const noteStarts=replyBlockStarts(notes),latest=document.createElement("span");latest.className="work-latest";latest.textContent=latestWebNote(notes,noteStarts.at(-1)??0);summary.append(latest)}
          details.append(summary,body);row.append(details);appendReplySegments(body,message,notes,settled.filter(agent=>(agent.textBlock??0)<=work.noteBlocks),session,0,true);appendReplySegments(row,message,answer,settled.filter(agent=>(agent.textBlock??0)>work.noteBlocks),session,work.noteBlocks,false,countReplyCheckpoints(notes));return}}
      appendReplySegments(row,message,text,activityModel&&activityModel.hasActivity?[]:settled,session,0)}
    // Reply text with each finished subagent's card after the block it ended on; `base` blocks came before `text`.
    function appendReplySegments(row,message,text,settled,session,base,notes=false,checkpoints=0){const live=webLiveReplyID(session)===message.id,appendText=part=>{if(part){appendReplyProse(row,part,message.id,live,checkpoints);checkpoints+=countReplyCheckpoints(part)}};
      if(!settled.length){appendText(text);return}const groups=new Map();for(const agent of settled){const block=Math.max(0,(agent.textBlock??0)-base);if(!groups.has(block))groups.set(block,[]);groups.get(block).push(agent)}
      const starts=replyBlockStarts(text);let from=0;for(const block of [...groups.keys()].sort((a,b)=>a-b)){const to=Math.max(from,block===0?0:block<starts.length?starts[block]:text.length);appendText(text.slice(from,to).replace(/\\s+$/,""));from=to;appendSubagents(row,groups.get(block),session.id,message.id,block+base)}appendText(text.slice(from))}
    // Running subagents stay pinned at the bottom of the chat; finished ones return to their reply.
    function renderPinnedSubagents(sessionID,pinned){const bar=$("liveSubagents");bar.replaceChildren(...pinned.map(([agent,messageID])=>subagentCard(sessionID,agent,messageID)));bar.classList.toggle("hidden",!pinned.length)}
    setInterval(()=>{for(const meta of document.querySelectorAll(".subagent-meta[data-live]")){try{meta.textContent=subagentMeta(JSON.parse(meta.dataset.live))}catch{}}},1000);
    function statusIcon(state){const icon=document.createElement("span");icon.className=`status-icon ${state}`;icon.textContent=state==="running"?"•":state==="succeeded"?"✓":state==="failed"?"×":"–";return icon}
    function remember(details,key){details.open=expanded.has(key);details.addEventListener("toggle",()=>{if(details.open)expanded.add(key);else expanded.delete(key)});return details}
    function appendDetail(parent,label,value){if(!value)return;const section=document.createElement("section"),title=document.createElement("div"),content=document.createElement("pre");title.className="detail-label";title.textContent=label;content.textContent=value;section.append(title,content);parent.append(section)}
    // Large steps come without input and output (detailBytes): they load when the step is opened.
    const stepDetails=new Map();
    function appendActivity(parent,activity,messageID,sessionID){const deferred=!activity.input&&!activity.output&&activity.detailBytes>0,hasDetails=Boolean(activity.input||activity.output||deferred),row=document.createElement(hasDetails?"details":"div");row.className="step";
      const head=document.createElement(hasDetails?"summary":"div");if(!hasDetails)head.className="step-static";head.append(statusIcon(activity.state));const title=document.createElement("span");title.className="step-title";title.textContent=activity.title||activity.toolName;const tool=document.createElement("span");tool.className="tool-name";tool.textContent=activity.toolName;head.append(title,tool);row.append(head);
      if(hasDetails){remember(row,`activity:${messageID}:${activity.id}`);const body=document.createElement("div");body.className="step-details";
        if(deferred){const owner=sessionID||selected,key=`${owner}:${messageID}:${activity.id}:${activity.detailBytes}`;
          const fill=async()=>{let step=stepDetails.get(key);if(!step){body.textContent="Loading this step…";try{step=(await api(`/api/v1/sessions/${encodeURIComponent(owner)}/messages/${encodeURIComponent(messageID)}/steps/${encodeURIComponent(activity.id)}`)).step;stepDetails.set(key,step)}catch(error){body.textContent=`Couldn't load this step: ${error.message}`;return}}
            body.textContent="";appendDetail(body,"Input",step.input);appendDetail(body,"Output",step.output)};
          row.addEventListener("toggle",()=>{if(row.open)fill()});if(row.open)fill()}
        else{appendDetail(body,"Input",activity.input);appendDetail(body,"Output",activity.output)}
        row.append(body)}parent.append(row)}
    function appendActivities(parent,activities,messageID,sessionID){if(!activities.length)return;const disclosure=remember(document.createElement("details"),`steps:${messageID}`);disclosure.className="disclosure steps";
      const states=activities.map(item=>item.state),state=states.includes("running")?"running":states.includes("failed")?"failed":states.includes("cancelled")?"cancelled":"succeeded";const summary=document.createElement("summary");summary.append(statusIcon(state));
      const label=document.createElement("span");const noun=activities.length===1?"step":"steps";label.textContent=state==="running"?`Working · ${activities.length} ${noun}`:`${activities.length} ${noun}`;summary.append(label);disclosure.append(summary);
      const body=document.createElement("div");body.className="disclosure-body";for(const activity of activities)appendActivity(body,activity,messageID,sessionID);disclosure.append(body);parent.append(disclosure)}
    // Long reasoning comes as step titles (reasoningBytes, reasoning=summary): its text loads when it's opened, kept per message.
    const reasoningTexts=new Map();
    function reasoningText(steps){return (steps||[]).map(step=>[step.title,step.text].filter(Boolean).join("\\n\\n")).join("\\n\\n")}
    function appendThinking(parent,text,messageID,loadFrom,live){if(!text&&!loadFrom)return;const details=remember(document.createElement("details"),`thinking:${messageID}`);details.className="disclosure";const summary=document.createElement("summary");const label=document.createElement("span");label.textContent="Reasoning";summary.append(label);const body=document.createElement("div");body.className="disclosure-body prose";body.textContent=text||reasoningTexts.get(messageID)||"";details.append(summary,body);parent.append(details);
      if(text||!loadFrom)return;const sessionID=loadFrom.sessionID;
      async function load(){if(!details.open||(reasoningTexts.has(messageID)&&!live))return;body.textContent=reasoningTexts.get(messageID)||"Loading the reasoning…";
        try{const data=await api(`/api/v1/sessions/${encodeURIComponent(sessionID)}/messages/${encodeURIComponent(messageID)}/reasoning`);const full=reasoningText(data.reasoning);reasoningTexts.set(messageID,full);if(reasoningTexts.size>100)reasoningTexts.delete(reasoningTexts.keys().next().value);body.textContent=full}
        catch(error){if(!reasoningTexts.has(messageID))body.textContent=`Couldn't load the reasoning: ${error.message}. Close and open it to try again.`}}
      // A re-render (each poll) reuses what loaded; opening it again reads a reply still being written anew.
      details.addEventListener("toggle",load);if(details.open&&!reasoningTexts.has(messageID))load()}
    // @-mention a tab: "@" at the start of a word suggests the open tabs this one may look into; a picked tab is sent as @[Label](cantrip-tab:<ID>) so the model acts on exactly that tab (TabMentions on the Mac).
    const mentionTokenPattern=/@\\[([^\\[\\]\\n]{1,120})\\]\\(cantrip-tab:([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\\)/g,mentionOpeners="([{\\"'“‘";
    function mentionLabel(title){const label=String(title??"").replace(/[\\[\\]]/g,"").split(/\\s+/).filter(Boolean).join(" ");return [...label].slice(0,60).join("").trim()||"tab"}
    function plainMentions(text){return String(text??"").replace(mentionTokenPattern,(_,label)=>"@"+label)}
    function mentionQuery(text,caret){text=String(text??"");if(caret==null)caret=text.length;if(caret<=0||caret>text.length)return null;const at=text.lastIndexOf("@",caret-1);if(at<0||at<caret-49)return null;
      if(at>0){const previous=text[at-1];if(!/\\s/.test(previous)&&!mentionOpeners.includes(previous))return null}
      const query=text.slice(at+1,caret);if(/[\\n\\r]/.test(query)||/^\\s/.test(query)||query.startsWith("["))return null;return {at,query}}
    function mentionFold(text){return String(text??"").normalize("NFD").replace(/\\p{M}/gu,"").toLowerCase().split(/\\s+/).filter(Boolean).join(" ")}
    function mentionProject(workdir){const path=String(workdir??"").replace(/\\/+$/,"");if(!path||path==="~"||/^\\/(Users|home)\\/[^/]+$/.test(path))return null;return path.split("/").pop()||null}
    // The "@" at `at` starts a picked mention's "@Label": the list stays closed there.
    function mentionPickedAt(text,at,picks){return picks.some(pick=>{const needle="@"+pick.label;if(!text.startsWith(needle,at))return false;const after=text[at+needle.length]??"";return !after||!/[\\p{L}\\p{N}_]/u.test(after)})}
    // A label stands for one ID: a second picked tab with the same title gets its project, then a number.
    function uniqueMentionLabel(row,picks){const base=mentionLabel(row.title),taken=new Set(picks.filter(pick=>pick.id!==row.id).map(pick=>pick.label));if(!taken.has(base))return base;
      // The title is shortened so the suffix always fits in the label.
      const suffixed=suffix=>mentionLabel([...base].slice(0,Math.max(1,60-[...suffix].length)).join("").trim()+suffix);
      if(row.project&&[...row.project].length<30){const withProject=suffixed(` (${row.project})`);if(!taken.has(withProject))return withProject}
      let number=2;while(taken.has(suffixed(` ${number}`)))number++;return suffixed(` ${number}`)}
    function mentionCandidates(session){if(!session?.supportsTabMentions)return [];const titles=new Map(sessionItems.map(item=>[item.id,item.title]));
      return sessionItems.filter(item=>item.mentionable===true&&item.id!==session.id).map(item=>({id:item.id,title:item.title||"Untitled",project:mentionProject(item.workdir),
        parentTitle:item.parentID?titles.get(item.parentID)||null:null,isStreaming:Boolean(item.isStreaming),needsAnswer:(item.pendingInputCount||0)>0,isWaiting:isSessionWaiting(item)}))}
    function mentionDetail(row,spoken=false){const parts=[],same=row.project&&row.project.toLowerCase()===String(row.title).toLowerCase();
      if(row.parentTitle)parts.push(`${spoken?"child":"Child"} of ${row.parentTitle}`);if(row.project&&!same)parts.push(spoken?`project ${row.project}`:row.project);
      if(row.needsAnswer)parts.push(spoken?"needs your answer":"Needs your answer");else if(row.isStreaming)parts.push(spoken?"working":"Working");else if(row.isWaiting)parts.push(spoken?"waiting":"Waiting");return parts.join(spoken?", ":" · ")}
    function matchMentions(query,candidates){const q=mentionFold(query),words=q.split(" ").filter(Boolean),rows=[];
      candidates.forEach((row,index)=>{const title=mentionFold(row.title),titleWords=title.split(/[ \\-_/.]+/).filter(Boolean);let score=null;
        if(!q||title.startsWith(q))score=0;else if(words.length&&words.every(word=>titleWords.some(part=>part.startsWith(word))))score=1;
        else if(title.includes(q))score=2;else if(row.project&&mentionFold(row.project).startsWith(q))score=3;if(score!==null)rows.push({row,score,index})});
      return rows.sort((a,b)=>a.score-b.score||a.index-b.index).slice(0,8).map(entry=>entry.row)}
    // Longest labels first, so "@TV" can't take the start of "@TV Remote".
    function encodeMentions(text,mentions){let result=String(text??"");
      for(const mention of [...mentions].sort((a,b)=>[...b.label].length-[...a.label].length)){const needle="@"+mention.label,token=`@[${mentionLabel(mention.label)}](cantrip-tab:${mention.id})`;let from=0;
        for(;;){const index=result.indexOf(needle,from);if(index<0)break;const before=index>0?result[index-1]:"",after=result[index+needle.length]??"";
          if((before&&!/\\s/.test(before)&&!mentionOpeners.includes(before))||(after&&/[\\p{L}\\p{N}_\\[]/u.test(after))){from=index+needle.length;continue}
          result=result.slice(0,index)+token+result.slice(index+needle.length);from=index+token.length}}
      return result}
    function mentionNode(label,id){const target=sessionItems.find(item=>item.mentionable===true&&String(item.id).toUpperCase()===String(id).toUpperCase()),node=document.createElement(target?"button":"span");
      node.className="mention";node.textContent="@"+label;
      if(target){node.type="button";node.title=`Open the tab “${target.title||label}”`;node.setAttribute("aria-label",`@${label}, mentioned tab. Opens it`);node.onclick=()=>openHandoffTab(target.id)}
      else node.title="Mentioned tab";return node}
    function appendMentionText(parent,text){const source=String(text??"");let last=0;
      source.replace(mentionTokenPattern,(match,label,id,offset)=>{if(offset>last)parent.append(source.slice(last,offset));parent.append(mentionNode(label,id));last=offset+match.length;return match});
      if(last<source.length)parent.append(source.slice(last))}
    function promptSlice(text,start,limit){let end=Math.min(text.length,start+limit);if(end<text.length&&text.charCodeAt(end-1)>=0xD800&&text.charCodeAt(end-1)<=0xDBFF)end--;return {text:text.slice(start,end),end}}
    function compactTokens(n){return n<1000?String(n):n<1e6?(n<1e5?(n/1000).toFixed(1):String(Math.round(n/1000)))+"k":(n/1e6).toFixed(1)+"M"}
    function tokenPercent(part,whole){if(!(whole>0))return "0%";const value=part/whole*100;return value>0&&value<1?"<1%":`${Math.round(value)}%`}
    function promptUsageSummary(u){if(u.contextTokens!=null)return `${compactTokens(u.contextTokens)} tokens of context${u.contextLimit>0?` · ${tokenPercent(u.contextTokens,u.contextLimit)} of ${compactTokens(u.contextLimit)}`:""}`;if(u.messageTokens!=null)return `About ${compactTokens(u.messageTokens)} tokens sent`;return `${compactTokens(u.inputTokens||0)} input tokens`}
    function appendPromptUsage(parent,u,messageID){const details=remember(document.createElement("details"),`usage:${messageID}`),summary=document.createElement("summary"),body=document.createElement("div"),n=value=>Number(value).toLocaleString();details.className="disclosure prompt-usage";summary.textContent=promptUsageSummary(u);summary.setAttribute("aria-label",`Prompt context: ${summary.textContent}`);
      const sent=[u.contextTokens!=null&&["Total",n(u.contextTokens)+(u.contextLimit>0?` of ${n(u.contextLimit)}`:"")],u.systemTokens!=null&&["System instructions",n(u.systemTokens)],u.toolTokens!=null&&["Tool definitions",n(u.toolTokens)],u.conversationTokens!=null&&["Conversation",n(u.conversationTokens)],u.messageTokens!=null&&["This message",`≈ ${n(u.messageTokens)}`],u.messageTokens!=null&&u.addedTokens>0&&["Added by Cantrip",`≈ ${n(u.addedTokens)}`]].filter(Boolean),run=[];
      if(u.modelCalls>0)run.push(["Model calls",n(u.modelCalls)],["Input tokens",n(u.inputTokens)+(u.inputTokens>0&&u.cachedInputTokens>0?` (${tokenPercent(u.cachedInputTokens,u.inputTokens)} cached)`:"")],["Output tokens",n(u.outputTokens)]);if(u.latestContextTokens!=null&&u.latestContextTokens!==u.contextTokens)run.push(["Latest context",n(u.latestContextTokens)]);body.className="usage-table";
      for(const [title,rows] of [["When sent",sent],["This run",run]]){if(!rows.length)continue;const heading=document.createElement("div"),list=document.createElement("dl");heading.className="usage-title";heading.textContent=title;for(const [label,value] of rows){const term=document.createElement("dt"),detail=document.createElement("dd");term.textContent=label;detail.textContent=value;list.append(term,detail)}body.append(heading,list)}
      const note=document.createElement("p");note.className="muted";note.textContent="Token counts come from the model provider. “This message” includes memory and context Cantrip added, estimated at about 4 characters per token. Run totals include subagents and every step’s model call.";body.append(note);details.append(summary,body);parent.append(details)}
    function appendPrompt(parent,text){const preview=document.createElement("div"),page=promptSlice(text,0,1200),long=page.end<text.length;preview.className=`prompt-preview${long?" clipped":""}`;if(page.text.includes("](cantrip-tab:"))appendMentionText(preview,page.text);else preview.textContent=page.text;parent.append(preview);
      if(long){const button=document.createElement("button");button.className="control quiet";button.textContent="Read full prompt";button.onclick=()=>readPrompt(text.includes("](cantrip-tab:")?plainMentions(text):text);parent.append(button)}}
    let readingPrompt="",promptStarts=[0],promptEnd=0;
    function renderPromptPage(){const page=promptSlice(readingPrompt,promptStarts[promptStarts.length-1],4000);promptEnd=page.end;$("promptPage").textContent=page.text;$("promptPage").scrollTop=0;$("promptNumber").textContent=`Page ${promptStarts.length}`;$("promptPrevious").disabled=promptStarts.length===1;$("promptNext").disabled=promptEnd===readingPrompt.length}
    function readPrompt(text){readingPrompt=text;promptStarts=[0];$("promptTitle").textContent="Full prompt";renderPromptPage();$("promptReader").showModal()}
    $("promptPrevious").onclick=()=>{if(promptStarts.length>1){promptStarts.pop();renderPromptPage()}};
    $("promptNext").onclick=()=>{if(promptEnd<readingPrompt.length){promptStarts.push(promptEnd);renderPromptPage()}};
    $("promptDownload").onclick=()=>{const url=URL.createObjectURL(new Blob([readingPrompt],{type:"text/plain;charset=utf-8"})),link=document.createElement("a");link.href=url;link.download="cantrip-prompt.txt";link.click();setTimeout(()=>URL.revokeObjectURL(url),1000)};
    $("promptDone").onclick=()=>$("promptReader").close();
    $("promptReader").addEventListener("close",()=>{readingPrompt="";promptStarts=[0];$("promptPage").textContent=""});
    // Cantrip Home handoffs: one card per handoff. It starts under the reply that made it; once
    // the tab reports back (asks, finishes, fails, stops) the result card posted into Home's chat
    // takes over and the original is hidden. Tab output is shown as text only, never as markup.
    function handoffClock(seconds){return seconds?new Date(seconds*1000).toLocaleTimeString([],{hour:"numeric",minute:"2-digit"}):""}/* Earlier failed runs and the tab's resumes ("Failed 1:05 PM · resumed 1:20 PM"); the card's state is the latest run's. */function handoffHistory(events){if(!Array.isArray(events))return "";const today=new Date().toDateString(),line=events.filter(e=>e&&e.at&&e.event).map(e=>{const d=new Date(e.at*1000);return `${e.event} ${d.toDateString()===today?handoffClock(e.at):d.toLocaleString([],{month:"short",day:"numeric",hour:"numeric",minute:"2-digit"})}`}).join(" · ");return line?line[0].toUpperCase()+line.slice(1):""}
    function handoffDuration(start,end){const total=Math.max(0,Math.round(end-start));if(total<60)return `${total}s`;const minutes=Math.round(total/60);return minutes<60?`${minutes}m`:`${Math.floor(minutes/60)}h ${minutes%60}m`}
    function openHandoffTab(id){if(!sessionItems.some(s=>s.id===id)&&!agentSessionMap.has(id)){$("actionError").textContent="That tab is no longer open.";return}$("actionError").textContent="";selectTab(id);renderedPayload="";refresh()}
    function handoffCardElement({state,label,tabID,tabTitle,summary,detail,time,result,isAgent,consultedAgents,history}){const card=document.createElement("section"),tab=tabTitle||(isAgent?"Specialist Agent":"Project tab");
      card.className=`handoff-card ${state}${result?" result":""}`;card.setAttribute("role","group");card.setAttribute("aria-label",`${label}, ${tab}`);
      const head=document.createElement("div");head.className="handoff-head";const icon=document.createElement("span");icon.className=`handoff-icon ${state}`;icon.setAttribute("aria-hidden","true");
      icon.textContent={completed:"✓",failed:"!",cancelled:"–",needsInput:"?",queued:"◷",running:"•",working:"•"}[state]||"•";
      const title=document.createElement("div");title.className="handoff-title";const strong=document.createElement("strong");strong.textContent=label;const chip=document.createElement("span");chip.className="handoff-tab";chip.textContent=tab;title.append(strong,chip);head.append(icon,title);card.append(head);
      if(Array.isArray(consultedAgents)&&consultedAgents.length){const consulted=document.createElement("div");consulted.className="handoff-summary";consulted.textContent=`Consulted ${consultedAgents.map(a=>`@${a}`).join(", ")} (read-only)`;card.append(consulted)}
      if(summary){const line=document.createElement("div");line.className="handoff-summary";line.textContent=summary;card.append(line)}
      if(detail){const text=document.createElement("p");text.className="handoff-detail";text.textContent=detail;card.append(text)}if(history){const past=document.createElement("p");past.className="handoff-history";past.textContent=history;card.append(past)}
      const foot=document.createElement("div");foot.className="handoff-foot";const when=document.createElement("span");when.textContent=time;foot.append(when);
      if(tabID){const open=document.createElement("button");open.className="control quiet handoff-open";open.textContent=isAgent?"Open chat":"Open tab";open.setAttribute("aria-label",isAgent?`Open ${tab} chat`:`Open ${tab} tab`);open.onclick=()=>openHandoffTab(tabID);foot.append(open)}
      card.append(foot);return card}
    function handoffCard(handoff){const needs=handoff.status==="running"&&(handoff.needsInput||handoff.latestStatus==="Needs your answer"||handoff.latestStatus==="Waiting for your input"),state=needs?"needsInput":handoff.status,isAgent=handoff.isAgent===true;
      const where=handoff.childTab?"child tab":"tab",baseLabel=needs?"Needs Input":(isAgent?{queued:"Queued",running:"Working",completed:"Complete",failed:"Failed",cancelled:"Stopped"}:{queued:"Queued in tab",running:`Working in ${where}`,completed:`Done in ${where}`,failed:`Failed in ${where}`,cancelled:"Stopped"})[handoff.status]||"Handed off";
      const label=handoff.batchTotal>1?`${baseLabel} · Step ${handoff.batchIndex}/${handoff.batchTotal}`:baseLabel;
      const detail=handoff.onCompleteSummary?`On complete: ${handoff.onCompleteSummary}`:undefined;
      const time=handoff.finishedAt?`Took ${handoffDuration(handoff.startedAt,handoff.finishedAt)}`:handoff.startedAt?`Started ${handoffClock(handoff.startedAt)}`:"";
      return handoffCardElement({state,label,tabID:handoff.tabID,tabTitle:handoff.tabTitle,summary:handoff.summary||handoff.prompt,detail,time,isAgent})}
    function freshStartDivider(message){const divider=document.createElement("p");divider.className="fresh-start";divider.dataset.messageId=message.id;divider.textContent=message.text||"Started fresh — earlier messages aren't sent to the model";return divider}
    function handoffResultCard(result){if(result.isAgent===true)return agentResultCard(result);const label=(result.kind==="ask"?{working:"Asked tab",needsInput:"Needs your answer first",completed:"Answer from tab",failed:"Couldn't answer",cancelled:"Question stopped"}:{working:`Working in ${result.parentTabTitle!=null?"child tab":"tab"}`,needsInput:"Needs your answer",completed:`Done in ${result.parentTabTitle!=null?"child tab":"tab"}`,failed:`Failed in ${result.parentTabTitle!=null?"child tab":"tab"}`,cancelled:"Stopped"})[result.state]||"Handoff update";
      const time=result.finishedAt?`Finished ${handoffClock(result.finishedAt)} · took ${handoffDuration(result.startedAt,result.finishedAt)}`:`Updated ${handoffClock(result.updatedAt)}`;
      return handoffCardElement({state:result.state,label,tabID:result.tabID,tabTitle:result.tabTitle,summary:result.summary,detail:result.detail,time,result:true,isAgent:false,consultedAgents:result.consultedAgents,history:handoffHistory(result.history)})}
    // Child tabs: a queued message runs in its own tab (and branch) and merges back; the parent shows
    // one card. Its tag opens the thread: the request, the child's replies and the files it changed.
    function branchGlyph(){const svg=document.createElementNS("http://www.w3.org/2000/svg","svg");svg.setAttribute("viewBox","0 0 16 16");svg.setAttribute("aria-hidden","true");svg.setAttribute("class","branch-glyph");
      svg.innerHTML='<circle cx="4.5" cy="3.5" r="1.6"/><circle cx="4.5" cy="12.5" r="1.6"/><circle cx="11.5" cy="5" r="1.6"/><path d="M4.5 5.1v5.8M11.5 6.6c0 3.2-7 2-7 4.3"/>';return svg}
    const childVerbs={open:"open it",requeue:"move it back to this tab",discard:"discard it",resolve:"start the merge",keepParent:"keep that version",keepChild:"keep that version",leave:"leave it unmerged",retry:"try the merge again",merge:"merge it",moveToBase:"move it onto the base branch"};
    // Home's Muse request: the exact text Send delivers. Nothing reaches Muse until Send.
    function museRequestCard(card){const box=document.createElement("section");box.className=`muse-card ${card.state}`;box.setAttribute("role","group");box.setAttribute("aria-label",`Request for your Muse: ${card.title}`);
      const label=document.createElement("span"),title=document.createElement("strong"),text=document.createElement("p"),status=document.createElement("p");label.className="muse-label";label.textContent=card.demo?"Request for your Muse · demo account":"Request for your Muse";
      title.textContent=card.title;text.className="muse-text";text.textContent=card.text;status.className="muse-status";status.textContent=card.statusLine||"";box.append(label,title,text,status);
      if((card.actions||[]).includes("send")){const row=document.createElement("div"),send=document.createElement("button"),edit=document.createElement("button"),cancel=document.createElement("button");row.className="muse-actions";
        send.type=edit.type=cancel.type="button";send.className="control primary";send.textContent=card.sendLabel||"Send";send.onclick=()=>museAction(card,"send",card.text,card.state==="held",send);
        edit.className="control";edit.textContent="Edit";edit.onclick=()=>museEditor(card);cancel.className="control quiet";cancel.textContent="Cancel";cancel.onclick=()=>museAction(card,"cancel",null,false,cancel);row.append(send,edit,cancel);box.append(row)}
      return box}
    async function museAction(card,name,text,override,button){if(name==="send"&&override&&!confirm(`Send this to Muse anyway? The Privacy Gate found ${(card.findings||[]).join(", ")||"private details"}. Muse runs on Meta's servers.`))return false;
      $("actionError").textContent="";if(button)button.disabled=true;const body={};if(text!=null)body.text=text;if(override)body.override=true;
      try{await api(`/api/v1/muse/requests/${card.id}/${name}`,{method:"POST",body:JSON.stringify(body)});renderedPayload="";await refresh();return true}
      catch(error){$("actionError").textContent=`Couldn't ${name} the Muse request: ${error.message}`;if(button)button.disabled=false;return false}}
    function museEditor(card){const dialog=document.createElement("dialog"),heading=document.createElement("h2"),area=document.createElement("textarea"),note=document.createElement("p"),row=document.createElement("div");dialog.className="muse-editor";dialog.setAttribute("aria-label",`Edit ${card.title}`);
      heading.textContent=card.title;area.value=card.text;area.rows=10;area.maxLength=4000;area.setAttribute("aria-label","Text to send to Muse");note.className="muted";note.textContent="Send delivers exactly this text. The Privacy Gate checks it again.";row.className="muse-actions";
      const send=document.createElement("button"),save=document.createElement("button"),discard=document.createElement("button");send.type=save.type=discard.type="button";send.className="control primary";send.textContent="Send";save.className="control";save.textContent="Save";discard.className="control quiet";discard.textContent="Discard";
      send.onclick=async()=>{if(await museAction(card,"send",area.value,false,send))dialog.close()};save.onclick=async()=>{if(await museAction(card,"edit",area.value,false,save))dialog.close()};discard.onclick=()=>dialog.close();
      dialog.addEventListener("close",()=>dialog.remove());row.append(send,save,discard);dialog.append(heading,area,note,row);document.body.append(dialog);dialog.showModal();area.focus()}
    async function childAction(sessionID,child,name,button){if(name==="open"&&sessionItems.some(s=>s.id===child.id)){openHandoffTab(child.id);return}
      if(name==="discard"&&!confirm(`Discard child tab “${child.title}”?${child.branch?` Its work on ${child.branch} is deleted.`:""}`))return;
      if(name==="requeue"&&!confirm(`Run “${child.title}” in this tab instead? The child tab stops${child.branch?` and its work on ${child.branch} is deleted`:""}. The request goes back to the front of this tab's queue.`))return;
      $("actionError").textContent="";if(button)button.disabled=true;
      try{await api(`/api/v1/sessions/${sessionID}/children/${child.id}/${name}`,{method:"POST"});if(name==="open")selectTab(child.id);renderedPayload="";await refresh()}
      catch(error){$("actionError").textContent=`Couldn't ${childVerbs[name]||"do that"}: ${error.message}`;if(button)button.disabled=false;if(error.status===409){renderedPayload="";void refresh()}}}
    function childChip(child){const chip=document.createElement(child.waitsForApproval?"button":"span"),icon=document.createElement("span");chip.className=`child-chip ${{working:"work",needsInput:"work",conflict:"work",merged:"ok",noChanges:"ok",failed:"bad"}[child.state]||""}`;
      icon.setAttribute("aria-hidden","true");icon.textContent={needsInput:"?",finished:"◷",merged:"✓",noChanges:"✓",conflict:"⚠",unmerged:"–",failed:"!",stopped:"–",discarded:"–",requeued:"↩"}[child.state]||"•";
      if(child.state==="working"||child.state==="merging")icon.className="child-pulse";chip.append(icon,child.statusLine);if(child.waitsForApproval){chip.type="button";chip.classList.add("approval");chip.title="Show the approval in the Inspector";chip.append(" ›");chip.onclick=()=>openRepositoryApproval(child.repoName)}return chip}
    function childExcerpt(text){const pre=document.createElement("pre");pre.className="child-excerpt";pre.tabIndex=0;pre.setAttribute("aria-label","Conflicting lines");
      for(const [index,line] of text.split("\\n").entries()){if(index)pre.append("\\n");const span=document.createElement("span");span.className=line.startsWith(" ")||line==="…"?"ctx":line.startsWith("child ")?"theirs":"ours";span.textContent=line;pre.append(span)}return pre}
    function childFiles(files){const line=document.createElement("p");line.className="child-files";
      files.slice(0,8).forEach((file,index)=>{if(index)line.append(" · ");const code=document.createElement("code");code.textContent=file.path;line.append(code,` +${file.added} −${file.removed}`)});
      if(files.length>8)line.append(` · ${files.length-8} more`);return line}
    function childQuestion(sessionID,child){const box=document.createElement("div"),title=document.createElement("h4"),text=document.createElement("p"),files=child.conflictFiles||[],clean=child.cleanFileCount||0;
      box.className="child-question";box.setAttribute("role","group");title.id=`child-question-${child.id}`;title.textContent="Merge needs your answer";box.setAttribute("aria-labelledby",title.id);
      const name=document.createElement("strong"),base=document.createElement("code");name.textContent=child.title;base.textContent=child.baseBranch||"the parent's branch";
      text.append("Merging ",name," into ",base,clean?`: ${clean} ${clean===1?"file":"files"} merged cleanly, but both branches changed the same lines in `:": both branches changed the same lines in ");
      files.slice(0,4).forEach((file,index)=>{if(index)text.append(", ");const code=document.createElement("code");code.textContent=file;text.append(code)});if(files.length>4)text.append(` and ${files.length-4} more`);text.append(".");
      box.append(title,text);if(child.conflictExcerpt)box.append(childExcerpt(child.conflictExcerpt));
      if(child.note){const note=document.createElement("p");note.className="child-note";note.textContent=child.note;box.append(note)}
      const options=document.createElement("div");options.className="child-options";
      for(const [action,label] of [["resolve","Keep both, then run the tests (Recommended)"],["keepParent",`Keep ${child.baseBranch?`${child.baseBranch}'s`:"the parent's"} version`],["keepChild","Keep the child's version"],["leave","Leave it unmerged; I'll look"]]){
        if(!(child.actions||[]).includes(action))continue;const button=document.createElement("button");button.type="button";button.className=`control${action==="resolve"?" primary":""}`;button.textContent=label;button.onclick=()=>childAction(sessionID,child,action,button);options.append(button)}
      box.append(options);return box}
    // Thread tags (Home), drawn like inline replies in Messages: a reply from a different thread than the message above
    // shows a small copy of the prompt that started its thread, joined to it by a curved line in the margin (a tab's
    // handoff result or ask card always does: it's a reply to the message that asked), and a prompt whose replies other
    // messages split up, or that handed work to a tab, says "N Replies" (the Mac's threadReplies). Either opens the
    // whole thread over the blurred conversation, fetched from the Mac so it works before older messages load.
    let threadOpen=null;
    function threadQuote(sessionID,message){const wrap=document.createElement("div"),line=document.createElement("span"),quote=document.createElement("button"),text=document.createElement("span"),thread=message.thread;
      wrap.className="thread-link";line.className="thread-bracket";line.setAttribute("aria-hidden","true");quote.type="button";quote.className="thread-quote";quote.setAttribute("aria-label",`Reply to: ${thread.prompt}. Opens the thread`);quote.title="Open the thread";text.textContent=thread.prompt;quote.append(text);
      quote.onclick=()=>openThread({sessionID,threadID:thread.id,prompt:thread.prompt,messageID:message.id,opener:quote});wrap.append(line,quote);return wrap}
    function threadRepliesButton(sessionID,message,count){const button=document.createElement("button"),label=count===1?"1 Reply":`${count} Replies`;button.type="button";button.className="thread-replies";button.textContent=`${label} ›`;button.setAttribute("aria-label",`${label}. Opens the thread`);
      button.onclick=()=>openThread({sessionID,threadID:message.id,prompt:message.displayText??message.text,messageID:null,opener:button});return button}
    // Whether render() draws a row for a message.
    function drawsRow(message,answered){const subagents=message.subagents||[],subagentIDs=new Set(subagents.map(agent=>agent.id));
      return Boolean(message.text||message.thinking||(message.cards||[]).length||(message.activities||[]).some(activity=>!subagentIDs.has(activity.id))||subagents.some(agent=>!subagentActive(agent))||(message.delegations||[]).some(handoff=>!answered.has(handoff.id)))}
    // Rows after a quoted reply that stay in its thread share its line, as in Messages: it runs from the quote down the
    // margin past them ("start", "through") and turns into the last reply ("end"). Answers in the thread and empty replies
    // (which the Mac skips when placing quotes) stay in a run, but the line never ends on one.
    function threadLines(rows){const lines=new Map;let thread=null,run=[];
      const close=()=>{let end=-1;run.forEach((item,index)=>{if(item.anchor)end=index});if(end>0){lines.set(run[0].id,"start");for(let index=1;index<end;index++)lines.set(run[index].id,"through");lines.set(run[end].id,"end")}run=[];thread=null};
      for(const message of rows){const quiet=message.role==="assistant"&&!(message.text||"").trim()&&!message.delegations?.length&&!message.activities?.length;
        if(message.thread?.id&&message.role!=="user"){close();thread=message.thread.id;run=[{id:message.id,anchor:true}]}
        else if(thread&&message.role!=="freshStart"&&(quiet||message.threadID===thread))run.push({id:message.id,anchor:message.role!=="user"&&!quiet});
        else close()}
      close();return lines}
    function openThread(state){threadOpen={...state,token,page:null,error:null,scrolled:false,loading:false,again:false};fillThread();if(!$("threadView").open)$("threadView").showModal();$("threadClose").focus();loadThread()}
    // The whole thread, fetched again whenever the conversation changes while it's open; a failed refresh keeps what's shown.
    async function loadThread(){const state=threadOpen;if(!state)return;if(state.loading){state.again=true;return}state.loading=true;let changed=true;
      try{const data=await api(`/api/v1/sessions/${state.sessionID}/threads/${state.threadID}`);if(threadOpen!==state||token!==state.token)return;changed=JSON.stringify(data.thread)!==JSON.stringify(state.page);state.page=data.thread;state.error=null}
      catch(error){changed=!state.page;if(threadOpen===state&&!state.page)state.error=`Couldn't load this thread: ${error.message}`}
      finally{state.loading=false;if(threadOpen===state){if(changed)fillThread();if(state.again){state.again=false;loadThread()}}}}
    function fillThread(){const state=threadOpen,body=$("threadBody");if(!state)return;const top=body.scrollTop,page=state.page,count=page?.replyCount??page?.messages?.length??0;body.replaceChildren();$("threadCount").textContent=page?(count===1?"1 Reply":`${count} Replies`):"";
      const bubble=(text,id)=>{const notice=parseAutomatedNotice(text);if(notice){const el=automatedNoticeElement(notice,id?`thread:${id}`:null,"");if(id)el.dataset.messageId=id;body.append(el);return}const item=document.createElement("p");item.className="thread-bubble mine";item.textContent=text;if(id)item.dataset.messageId=id;body.append(item)};
      const note=text=>{const item=document.createElement("p");item.className="child-note thread-note";item.textContent=text;body.append(item)};
      bubble(page?page.prompt.text:state.prompt);
      if(!page){if(!state.error){note("Loading the thread…");return}note(state.error);const retry=document.createElement("button");retry.type="button";retry.className="control thread-retry";retry.textContent="Try Again";retry.onclick=()=>{state.error=null;fillThread();loadThread()};body.append(retry);return}
      if(page.hasEarlier)note("Earlier messages in this thread aren't shown.");
      for(const item of page.messages||[]){if(item.role==="user"){bubble(item.text,item.id);continue}
        const who=document.createElement("span"),reply=document.createElement("div");who.className="thread-who";who.textContent=item.tabTitle?(item.role==="error"?`${item.tabTitle} · Error`:item.tabTitle):item.role==="handoff"?"Handoff":item.role==="error"?"Error":"Home";reply.className="thread-bubble pip";reply.dataset.messageId=item.id;appendReplyProse(reply,item.text,`thread:${item.id}`);body.append(who,reply)}
      if(!state.scrolled&&state.messageID){const target=[...body.querySelectorAll("[data-message-id]")].find(node=>node.dataset.messageId===state.messageID);if(target){state.scrolled=true;target.scrollIntoView({block:"nearest"});return}}
      body.scrollTop=top}
    // Called after every transcript change: the open thread follows its conversation and closes with it.
    function followThread(sessionID){if(!threadOpen)return;if(threadOpen.sessionID!==sessionID||threadOpen.token!==token){$("threadView").close();return}loadThread()}
    $("threadClose").onclick=()=>$("threadView").close();
    $("threadView").addEventListener("click",event=>{if(event.target===$("threadView"))$("threadView").close()});
    $("threadView").addEventListener("close",()=>{const opener=threadOpen?.opener;threadOpen=null;$("threadBody").replaceChildren();if(opener?.isConnected)opener.focus()});
    function childBanner(session){const child=session.child,banner=document.createElement("div"),text=document.createElement("span"),stacked=(child.stackedOnTitle||"").trim();banner.className="child-banner";banner.setAttribute("role","note");
      text.textContent=`Child tab of ${child.parentTitle}${stacked?` · stacked on ${stacked}`:""}${child.branch?` · ${child.branch} → ${child.baseBranch||"the parent's branch"}`:""} · ${child.statusLine}`;banner.append(branchGlyph(),text);if(child.waitsForApproval){const review=document.createElement("button");review.type="button";review.className="control quiet child-link";review.textContent="Review Approval";review.onclick=()=>openRepositoryApproval(child.repoName);banner.append(review)}
      if(session.parentID){const back=document.createElement("button");back.type="button";back.className="control quiet child-link";back.textContent="Open parent";back.setAttribute("aria-label",`Open the parent tab, ${child.parentTitle}`);back.onclick=()=>openHandoffTab(session.parentID);banner.append(back)}return banner}
    async function queueAction(sessionID,item,name,button){$("actionError").textContent="";button.disabled=true;
      try{await api(`/api/v1/sessions/${sessionID}/queue/${item.id}/${name}`,{method:"POST"});renderedPayload="";await refresh()}
      catch(error){$("actionError").textContent=`Couldn't ${name==="fork"?"start a child tab":"send it now"}: ${error.message}`;button.disabled=false}}
    \(RemoteControlServer.webAppQueueScript)
    function render(session,prepend=false,progressOnly=false){const root=document.scrollingElement||document.documentElement,previousTop=root.scrollTop,previousHeight=root.scrollHeight,sessionID=session?.id||null,sameSession=sessionID===renderedSession,shouldFollow=!prepend&&!touchScrolling&&(followOutput||!sameSession),anchor=(prepend||(!shouldFollow&&sameSession))?visibleHistoryAnchor():null;
      if(session?.isCantripHome){personalHome=session;renderPersonalMascot()}
      $("inputBanner").classList.toggle("hidden",!session?.pendingInputs?.some(r=>r.kind==="secret"));$("inputBanner").textContent="Enter password securely";
      renderProgress(session);updateHistoryControls(session);const liveBox=$("messages"),box=document.createElement("div"),payload=JSON.stringify(session);if(sessionID===renderedSession&&payload===renderedPayload)return;
      if(liveWebReply?.frame!=null)cancelAnimationFrame(liveWebReply.frame);
      liveWebReply=null;
      const scrollRevision=++renderScrollRevision;renderedSession=sessionID;renderedPayload=payload;suppressScroll=true;historyScrollIntent=false;if(!sameSession)historyReading=false;$("resume").classList.toggle("hidden",!session?.canResume||Boolean(session?.continuableMessageIDs?.length));$("stop").classList.toggle("hidden",!session?.isStreaming);
      const pinned=[];if(!session){const empty=document.createElement("div");empty.className="empty";empty.textContent="No open sessions.";box.append(empty)}
      else{if(session.isLocalPrivate){const notice=document.createElement("p");notice.className="muted";notice.textContent="Private Local - saved on the Mac and available remotely. Self-hosted models; no cloud fallback. Configure the server in the tab menu.";box.append(notice)}
        if(session.child)box.append(childBanner(session));
        const tabCtrl=tabControlBar(session);if(tabCtrl)box.append(tabCtrl);
        const answered=new Set(session.messages.filter(m=>m.role==="handoff"&&m.handoffResult).map(m=>m.handoffResult.delegationID)),foldedConsults=foldWebConsultations(session.messages),lines=threadLines(session.messages.filter(message=>!foldedConsults.foldedIDs.has(message.id)&&drawsRow(message,answered))),privacyPending=privacyPendingID(session.messages),liveAssistantID=webLiveReplyID(session);
        for(const message of session.messages){const handoffs=(message.delegations||[]).filter(handoff=>!answered.has(handoff.id)),subagents=message.subagents||[],subagentIDs=new Set(subagents.map(agent=>agent.id)),activities=(message.activities||[]).filter(activity=>!subagentIDs.has(activity.id)),apps=message.apps||[],settled=subagents.filter(agent=>!subagentActive(agent));for(const agent of subagents)if(subagentActive(agent))pinned.push([agent,message.id]);for(const app of apps)box.append(mcpAppSlot(session.id,app));
          if(foldedConsults.foldedIDs.has(message.id))continue;
          if(!drawsRow(message,answered))continue;if(message.role==="freshStart"){box.append(freshStartDivider(message));continue}const row=document.createElement("article"),line=lines.get(message.id);let link=null;row.className=`message ${message.role}`;row.dataset.messageId=message.id;if(line)row.classList.add(`thread-${line}`);
          const isLiveMsg=Boolean(liveAssistantID&&message.id===liveAssistantID);
          if(isAssistantReply(message)){const head=document.createElement("div");head.className="msg-head";const who=document.createElement("span");who.className=(message.author&&(message.author.startsWith("Consolidated")||message.author.startsWith("Summary · ")))?"author consolidated":"msg-who";who.textContent=message.author||(session.isCantripHome?"Cantrip Home":"Cantrip");head.append(who);const clk=activityClock(message.createdAt);if(clk||isLiveMsg){const tm=document.createElement("span");tm.className="msg-clock";tm.textContent=[clk,isLiveMsg?"Working":""].filter(Boolean).join(" · ");head.append(tm)}row.append(head)}
          else if(message.author){const author=document.createElement("span");author.className=(message.author.startsWith("Consolidated")||message.author.startsWith("Summary · "))?"author consolidated":"author";author.textContent=message.author;row.append(author)}
          if(message.thread&&message.role!=="user"){row.classList.add("threaded");link=threadQuote(session.id,message);row.append(link)}
          let actModel=null;
          if(message.role==="user"){if(message.replyTo)appendQuotedReply(row,message.replyTo);const images=message.images||[],text=message.displayText??message.text,uClk=activityClock(message.createdAt),autoNotice=text?parseAutomatedNotice(text,message.automatedNotice):null;if(autoNotice)row.append(automatedNoticeElement(autoNotice,message.id,uClk));else{if(text)appendPrompt(row,text);if(uClk){const tm=document.createElement("span");tm.className="msg-clock";tm.textContent=uClk;row.append(tm)}}if(images.length)appendAttachments(row,session.id,images);if(message.privacy)row.append(privacyBadge(message.privacy));else if(message.id===privacyPending)row.append(privacyBadge({label:"Privacy check"},true));const replies=session.threadReplies?.[message.id];if(replies>0)row.append(threadRepliesButton(session.id,message,replies));if(message.promptUsage)appendPromptUsage(row,message.promptUsage,message.id)}else if(message.childResult)row.append(childResultCard(session.id,message.childResult,session));else if(message.role==="handoff"&&message.actionCard)row.append(actionBrokerCard(message.actionCard));else if(message.role==="handoff"&&message.museRequest)row.append(museRequestCard(message.museRequest));else if(message.role==="handoff"&&message.handoffResult){if(message.handoffResult.kind==="ask"){const strip=renderWebActivityStrip(standaloneConsultActivityModel(message,session));strip.dataset.messageId=message.id;row.append(strip)}else row.append(handoffResultCard(message.handoffResult))}else{if(message.role==="error")appendTurnEnd(row,message);actModel=buildWebTurnActivityModel(message,foldedConsults.byOwner.get(message.id)||[],session,isLiveMsg);appendReply(row,message,settled,session,actModel);if(message.role!=="error"&&!isLiveMsg)appendTurnEnd(row,message)}
          if(message.role==="error"&&session.supportsStartFresh&&message.id===session.repeatedErrorMessageID)appendErrorRecovery(row,session);
          if(message.role==="error"&&session.continuableMessageIDs?.includes(message.id))appendContinue(row,session,message.id);
          appendMessageTools(row,session,message,isLiveMsg);
          if(handoffs.length){const stack=document.createElement("div");stack.className="handoffs";for(const handoff of handoffs)stack.append(handoffCard(handoff));row.append(stack)}if(!actModel||!actModel.hasActivity)appendActivities(row.querySelector(".work-notes>.work-notes-body")||row,activities,message.id,session.id);
          if(message.isPreview){const button=document.createElement("button");button.className="control quiet";button.textContent="Load full message and details";button.onclick=async()=>{
            const requestToken=token;button.disabled=true;try{const data=await api(`/api/v1/sessions/${session.id}/messages/${message.id}`);if(token!==requestToken||selected!==session.id)return;
              const full=data.message,parts=[full.text];if(full.thinking)parts.push("Reasoning\\n"+full.thinking);for(const step of full.activities||[])parts.push([step.title,step.input,step.output].filter(Boolean).join("\\n"));readPrompt(parts.join("\\n\\n"));$("promptTitle").textContent="Message details"}
            catch(error){if(token===requestToken)$("historyError").textContent=`Could not load message details: ${error.message}`}finally{button.disabled=false}};row.append(button)}
          if(line==="start"&&link){const rest=document.createElement("div");rest.className="thread-rest";while(link.nextSibling)rest.append(link.nextSibling);row.append(rest)}box.append(row);if(isLiveBrowserMessage(session,message))box.append(browserSlot(session,message))}
        appendChatInputs(box,session);
        const queue=queueList(session);if(queue)box.append(queue);
        if(session.deliveryStatus){const note=document.createElement("div");note.className="run-status";note.textContent=session.deliveryStatus;box.append(note)}
        if(!sidebarLayout&&(session.isStreaming||session.queuedCount)){const status=document.createElement("div");status.className="run-status";if(session.isStreaming){status.append(thinkingMascotIndicator(session.isLocalPrivate))}const label=document.createElement("span");label.textContent=session.isStreaming?(session.status||"Working…"):`${session.queuedCount} queued`;status.append(label);box.append(status)}}
      lastRenderedSession=session;
      mcpReconcile(liveBox,box);pruneMacImages();renderPinnedSubagents(sessionID,pinned);
      if(progressOnly&&sameSession)refreshWebActivityInspector(session.messages.findLast(isAssistantReply)?.id);else renderActivityInspector(session);followThread(sessionID);
      settleConversationPosition(anchor,shouldFollow?root.scrollHeight:Math.min(previousTop+(prepend?root.scrollHeight-previousHeight:0),Math.max(0,root.scrollHeight-root.clientHeight)),shouldFollow,scrollRevision)}
    async function action(name,body){if(!selected)return;await api(`/api/v1/sessions/${selected}/${name}`,{method:"POST",body:body?JSON.stringify(body):undefined});await refresh()}
    async function closeSession(id){$("actionError").textContent="";try{const data=await api(`/api/v1/sessions/${id}/close`,{method:"POST"});if(selected===id)selectTab(data.session.id);renderedPayload="";await refresh()}
      catch(error){$("actionError").textContent=`Close failed: ${error.message}`}}
    $("pairButton").onclick=async()=>{resetPersonalMascot();if(desktopState)await endDesktop();clearUIReloadState();historyCache.clear();clearMacImages();expandedHistory.clear();historyPaused.clear();forceFullResync.clear();unreconciledSSEMessages.clear();tabDrafts.clear();tabReplyTargets.clear();childConversations.clear();selected=null;$("draft").value="";renderReplyBanner();tokenHandoff=null;clusterForget();token=$("token").value.trim();try{await api("/api/v1/sessions");localStorage.cantripToken=token;connection(true);pair(false);refresh()}
      catch(error){$("pairError").textContent=error.message}};
    // Location: off by default. While on, each message carries this device's location (about 1 km
    // unless Precise) and time zone; a fix is reused for up to 15 minutes. Needs a secure (https) page.
    const locationMaxAge=15*60*1000;let locationFix=null;
    function locationPref(key){return localStorage.getItem(key)==="1"}
    function locationAvailable(){return window.isSecureContext&&!!navigator.geolocation}
    function renderLocationButton(){const on=locationPref("cantripShareLocation"),button=$("locationButton");button.classList.toggle("location-on",on);button.setAttribute("aria-label",on?"Location sharing is on":"Location sharing is off");button.title=`Location: ${on?"On":"Off"}. Share this device's location with your messages`}
    function readLocation(){return new Promise(resolve=>{if(!locationAvailable())return resolve({error:"Location needs this page's secure (https) address, such as your Mac's Tailscale address."});
      navigator.geolocation.getCurrentPosition(pos=>resolve({pos}),error=>resolve({error:error.code===1?"Location permission is off for this page in your browser.":"This device couldn't find its location."}),{enableHighAccuracy:locationPref("cantripPreciseLocation"),maximumAge:locationMaxAge,timeout:10000})})}
    async function messageLocation(){if(!locationPref("cantripShareLocation"))return null;const precise=locationPref("cantripPreciseLocation");
      if(!locationFix||Date.now()-locationFix.at>locationMaxAge||locationFix.precise!==precise){const result=await readLocation();if(!result.pos){locationFix=null;return null}
        locationFix={at:Math.min(Date.now(),result.pos.timestamp||Date.now()),precise,latitude:result.pos.coords.latitude,longitude:result.pos.coords.longitude,accuracy:result.pos.coords.accuracy}}
      const round=value=>precise?Math.round(value*1e5)/1e5:Math.round(value*100)/100;
      return {latitude:round(locationFix.latitude),longitude:round(locationFix.longitude),accuracy:Math.round(precise?locationFix.accuracy:Math.max(1000,locationFix.accuracy)),precise,
        timeZone:Intl.DateTimeFormat().resolvedOptions().timeZone,age:Math.max(0,Math.round((Date.now()-locationFix.at)/1000)),device:"browser"}}
    async function checkLocation(){setText($("locationStatus"),"Finding this device's location…");const result=await readLocation();
      if(result.pos)locationFix={at:Math.min(Date.now(),result.pos.timestamp||Date.now()),precise:locationPref("cantripPreciseLocation"),latitude:result.pos.coords.latitude,longitude:result.pos.coords.longitude,accuracy:result.pos.coords.accuracy};
      setText($("locationStatus"),result.pos?`Location found${locationPref("cantripPreciseLocation")?"":"; it's sent rounded to about 1 km"}.`:result.error)}
    $("locationButton").onclick=()=>{$("locationShare").checked=locationPref("cantripShareLocation");$("locationPrecise").checked=locationPref("cantripPreciseLocation");$("locationPrecise").disabled=!$("locationShare").checked;
      setText($("locationStatus"),locationAvailable()?"":"Location needs this page's secure (https) address, such as your Mac's Tailscale address.");$("locationEditor").showModal()};
    $("locationShare").onchange=()=>{localStorage.setItem("cantripShareLocation",$("locationShare").checked?"1":"0");$("locationPrecise").disabled=!$("locationShare").checked;locationFix=null;renderLocationButton();
      if($("locationShare").checked)checkLocation();else setText($("locationStatus"),"Off. Weather uses the Mac's location; Cantrip asks where you are for anything near you.")};
    $("locationPrecise").onchange=()=>{localStorage.setItem("cantripPreciseLocation",$("locationPrecise").checked?"1":"0");locationFix=null;if($("locationShare").checked)checkLocation()};
    renderLocationButton();
    $("replyCancel").onclick=()=>setReplyTarget(selected,null);
    $("send").onclick=async()=>{const text=$("draft").value.trim();if(!text)return;const sessionID=selected,requestToken=token,mode=$("mode").value,replyTarget=tabReplyTargets.get(sessionID)||null,body={text:encodeMentions(text,currentMentions()),mode};
      if(mode==="auto"&&chatInputReply?.sessionID===sessionID&&chatInputReply.token===requestToken)body.inputRequestID=chatInputReply.id;
      else if(replyTarget){body.replyTo={messageID:replyTarget.messageID,...(replyTarget.quote?{quote:replyTarget.quote}:{}),...(replyTarget.sourceSessionID?{sourceSessionID:replyTarget.sourceSessionID}:{})}}
      suggestedTab=null;$("connectSuggestion").classList.add("hidden");$("send").disabled=true;try{if(!body.inputRequestID){const location=await messageLocation();if(location)body.location=location}
        await action("messages",body);if(selected===sessionID&&token===requestToken){if(tabReplyTargets.get(sessionID)===replyTarget)setReplyTarget(sessionID,null);if($("draft").value.trim()===text){$("draft").value="";tabMentionLists.delete(sessionID);renderMentionChips();syncMentions()}$("mode").value="auto"}}
      catch(error){$("actionError").textContent=`Send failed: ${error.message}. Check the session before resending.`}finally{$("send").disabled=false;scheduleUIReload()}};
    // Backend slash commands: the tab agent's commands, custom commands and skills, suggested while the composer holds a lone "/token".
    function slashToken(text){if(typeof text!=="string"||!text.startsWith("/")||/\\s/.test(text))return null;const query=text.slice(1);return query.includes("/")?null:query.toLowerCase()}
    function slashCommandScore(command,query){const name=String(command?.name||"").toLowerCase();if(!name)return null;if(!query)return 1;
      if(name===query)return 0;if(name.startsWith(query))return 1;
      if(Array.isArray(command.aliases)&&command.aliases.some(alias=>String(alias).toLowerCase().startsWith(query)))return 2;
      const bare=value=>value.replace(/[-_:]/g,""),bareQuery=bare(query);
      if(name.includes(query)||(bareQuery&&bare(name).includes(bareQuery)))return 3;
      if([...query].length>=2&&String(command.description||"").toLowerCase().split(/[^\\p{L}\\p{M}\\p{N}]+/u).some(word=>word.startsWith(query)))return 4;
      return null}
    function matchCommands(commands,query){const rows=[];
      (Array.isArray(commands)?commands:[]).forEach((command,index)=>{const score=slashCommandScore(command,query);if(score!==null)rows.push({command,score,index,unavailable:command.availability==="unavailable"})});
      rows.sort((a,b)=>Number(a.unavailable)-Number(b.unavailable)||a.score-b.score||a.index-b.index);
      const shown=rows.slice(0,50),first=shown[0];
      return {rows:shown,highlighted:query!==""&&first&&first.score<=2&&!first.unavailable?0:-1}}
    // how: "tab" inserts only; "return" (also click or tap) sends commands that take no argument.
    function chooseCommand(command,how,canOpenModelSettings){if(!command||command.availability==="unavailable")return {kind:"none"};
      if(command.action==="modelSettings"&&canOpenModelSettings)return {kind:"modelSettings",text:""};
      const text=typeof command.insert==="string"?command.insert:"";if(!text)return {kind:"none"};
      if(how==="tab"||command.requiresInput||String(command.inputHint??"").trim())return {kind:"insert",text};
      return {kind:"send",text,send:text.trim()}}
    // A row shows exactly what it inserts: "/plan", or "$imagegen" for a Codex skill.
    function commandTitle(command){return String(command?.insert||"").trim().split(/\\s+/)[0]||`/${command?.name||""}`}
    function slashCommandsStale(entry,session,now){return !entry?.data||now-entry.at>=30000||entry.workdir!==(session?.workdir??null)||entry.modelRevision!==(session?.modelSettingsRevision??null)}
    const slashCache=new Map(),slashState={mode:null,dismissed:null,key:null,choice:null,signature:"",data:null,rows:[],highlighted:-1,open:false};let slashSequence=0,slashPointer=false;
    function slashSession(){return sessionItems.find(item=>item.id===selected)||null}
    // One request per tab at a time; a response is kept only for the tab, pairing and request sequence that asked for it.
    function loadSlashCommands(session){if(!session?.supportsBackendCommands||!token)return;const id=session.id,previous=slashCache.get(id);
      const entry=previous?.token===token?previous:{token,data:null,at:0,workdir:null,modelRevision:null,pending:0};
      if(entry.pending||!slashCommandsStale(entry,session,Date.now()))return;
      const sequence=++slashSequence,requestToken=token,workdir=session.workdir??null,modelRevision=session.modelSettingsRevision??null;entry.pending=sequence;slashCache.set(id,entry);
      for(const key of slashCache.keys())if(key!==id&&!sessionItems.some(item=>item.id===key))slashCache.delete(key);
      api(`/api/v1/sessions/${encodeURIComponent(id)}/commands`).then(data=>{if(slashCache.get(id)!==entry||entry.pending!==sequence||token!==requestToken)return;
          if(!Array.isArray(data?.commands))throw new Error("Invalid command list");
          Object.assign(entry,{pending:0,at:Date.now(),workdir,modelRevision,data:{revision:String(data.revision||""),status:typeof data.status==="string"?data.status.trim():"",
            commands:data.commands.filter(command=>typeof command?.name==="string"&&command.name)}})})
        .catch(()=>{if(slashCache.get(id)===entry&&entry.pending===sequence)entry.pending=0})
        .finally(()=>{if(selected===id)syncSlashCommands()})}
    function slashOption(row,index,canModel){const command=row.command,option=document.createElement("div"),cmd=document.createElement("span"),name=document.createElement("span");
      const hint=String(command.inputHint??"").trim(),description=String(command.description||"").trim(),source=String(command.source||"").trim(),note=typeof command.note==="string"?command.note.trim():"";
      option.id=`slashOption${index}`;option.className="slash-row";option.dataset.index=String(index);option.setAttribute("role","option");option.setAttribute("aria-selected","false");
      cmd.className="slash-cmd";name.className="slash-name";name.textContent=commandTitle(command);cmd.append(name);
      if(hint){const node=document.createElement("span");node.className="slash-hint";node.textContent=hint;cmd.append(node)}option.append(cmd);
      for(const [className,value] of [["slash-desc",description],["slash-source",source],["slash-note",note]])if(value){const node=document.createElement(className==="slash-note"?"div":"span");node.className=className;node.textContent=value;option.append(node)}
      option.setAttribute("aria-label",[commandTitle(command),description,source,note].filter(Boolean).join(", "));if(description)option.title=description;
      if(row.unavailable)option.setAttribute("aria-disabled","true");
      else option.setAttribute("aria-description",chooseCommand(command,"return",canModel).kind==="insert"?"Inserts the command":"Runs the command");
      option.onclick=()=>chooseSlashRow(index,"return");return option}
    function highlightSlashRow(index){const draft=$("draft"),list=$("slashList"),popover=$("slashPopover");if(!slashState.rows[index]||slashState.rows[index].unavailable)index=-1;
      slashState.highlighted=index;slashState.choice=index>=0?slashState.rows[index].command.name:null;
      for(const option of list.children)option.setAttribute("aria-selected",String(option.dataset.index===String(index)));
      const active=index>=0?list.children[index]:null;if(!active){draft.removeAttribute("aria-activedescendant");return}
      draft.setAttribute("aria-activedescendant",active.id);const top=active.offsetTop,bottom=top+active.offsetHeight;
      if(top<popover.scrollTop)popover.scrollTop=top;else if(bottom>popover.scrollTop+popover.clientHeight)popover.scrollTop=bottom-popover.clientHeight}
    // The list opens below the composer while it sits at the top of the page, and above it when more room is there.
    function placeSlashPopover(){const popover=$("slashPopover");if(popover.classList.contains("hidden"))return;const rect=$("draft").getBoundingClientRect(),view=window.visualViewport;
      const top=view?view.offsetTop:0,bottom=view?view.offsetTop+view.height:innerHeight,below=bottom-rect.bottom-12,above=rect.top-top-12,upward=above>below&&below<200;
      const limit=matchMedia("(max-width:620px)").matches?(bottom-top)*0.4:320;popover.classList.toggle("above",upward);
      popover.style.maxHeight=`${Math.round(Math.max(88,Math.min(limit,upward?above:below)))}px`}
    function syncSlashCommands(){const draft=$("draft"),popover=$("slashPopover"),list=$("slashList"),text=draft.value,session=slashSession(),query=slashToken(text);
      if(slashState.dismissed!==null&&slashState.dismissed!==text)slashState.dismissed=null;
      const mode=query!==null&&token&&session?.supportsBackendCommands&&document.activeElement===draft?session.id:null;
      if(mode&&mode!==slashState.mode)loadSlashCommands(session);slashState.mode=mode;
      const entry=mode?slashCache.get(mode):null,current=entry?.token===token?entry:null,data=current?.data||null,loading=Boolean(mode&&!data&&current?.pending);
      const matched=data?matchCommands(data.commands,query):{rows:[],highlighted:-1},status=data?.status||"";
      const visible=Boolean(mode)&&slashState.dismissed!==text&&(loading||matched.rows.length>0||Boolean(status));
      draft.setAttribute("aria-expanded",String(visible));popover.classList.toggle("hidden",!visible);slashState.open=visible;
      if(!visible){Object.assign(slashState,{rows:[],highlighted:-1,choice:null,key:null,signature:"",data:null});list.replaceChildren();draft.removeAttribute("aria-activedescendant");setText($("slashStatus"),"");return}
      const key=`${mode} ${query}`,canModel=Boolean(session.supportsModelSettings),signature=`${key} ${loading} ${canModel}`;let highlighted=matched.highlighted;
      if(data&&slashState.key===key&&slashState.choice!==null){const kept=matched.rows.findIndex(row=>row.command.name===slashState.choice&&!row.unavailable);if(kept>=0)highlighted=kept}
      slashState.key=data?key:null;slashState.rows=matched.rows;
      if(slashState.data!==data||slashState.signature!==signature){slashState.data=data;slashState.signature=signature;list.replaceChildren(...matched.rows.map((row,index)=>slashOption(row,index,canModel)));popover.scrollTop=0}
      $("slashLoading").classList.toggle("hidden",!loading);setText($("slashInfo"),status);$("slashInfo").classList.toggle("hidden",!status);
      placeSlashPopover();highlightSlashRow(highlighted);const count=matched.rows.length;
      setText($("slashStatus"),loading?"Loading commands…":`${count} command${count===1?"":"s"}${status?`. ${status}`:""}`)}
    function chooseSlashRow(index,how){const row=slashState.rows[index],session=slashSession(),draft=$("draft");if(!row||!session||slashState.mode!==session.id)return;
      const result=chooseCommand(row.command,how,Boolean(session.supportsModelSettings));if(result.kind==="none")return;
      draft.value=result.text;slashState.dismissed=null;
      if(result.kind==="modelSettings"){syncSlashCommands();editModelSettings(session);return}
      draft.focus();draft.setSelectionRange(result.text.length,result.text.length);syncSlashCommands();if(result.kind==="send")$("send").click()}
    // Returns true when the open suggestion list consumed the key.
    function slashKeydown(event){if(!slashState.open||event.isComposing||event.altKey||event.ctrlKey||event.metaKey)return false;const rows=slashState.rows;
      if(event.key==="ArrowDown"||event.key==="ArrowUp"){if(!rows.some(row=>!row.unavailable))return false;event.preventDefault();const step=event.key==="ArrowDown"?1:-1;let index=slashState.highlighted;
        do index=index<0?(step>0?0:rows.length-1):(index+step+rows.length)%rows.length;while(rows[index].unavailable);highlightSlashRow(index);return true}
      if(event.key==="Tab"&&!event.shiftKey&&slashState.highlighted>=0){event.preventDefault();chooseSlashRow(slashState.highlighted,"tab");return true}
      if(event.key==="Enter"&&!event.shiftKey){if(slashState.highlighted>=0){event.preventDefault();chooseSlashRow(slashState.highlighted,"return");return true}
        slashState.dismissed=$("draft").value;syncSlashCommands();return false}
      if(event.key==="Escape"){event.preventDefault();slashState.dismissed=$("draft").value;syncSlashCommands();return true}
      return false}
    const mentionState={open:false,key:null,signature:"",dismissed:null,rows:[],highlighted:-1};let mentionPointer=false;
    function currentMentions(){return selected?tabMentionLists.get(selected)||[]:[]}
    function setMentions(list){if(!selected)return;if(list.length)tabMentionLists.set(selected,list);else tabMentionLists.delete(selected)}
    function renderMentionChips(){const box=$("mentionChips"),list=currentMentions(),signature=list.map(mention=>`${mention.id} ${mention.label}`).join("\\n");if(box.dataset.signature===signature)return;box.dataset.signature=signature;
      box.replaceChildren(...list.map(mention=>{const chip=document.createElement("span"),label=document.createElement("span"),remove=document.createElement("button");chip.className="mention-chip";chip.setAttribute("role","listitem");
        label.textContent="@"+mention.label;label.title=`Sent with the ID of the tab “${mention.label}”`;remove.type="button";remove.textContent="×";remove.title="Remove mention";remove.setAttribute("aria-label",`Remove mention ${mention.label}`);
        remove.onclick=()=>removeMention(mention);chip.append(label,remove);return chip}))}
    // Deleting a mention's "@Label" text drops its chip.
    function mentionToken(mention){return `@[${mentionLabel(mention.label)}](cantrip-tab:${mention.id})`}
    // All picks are matched together, so "@TV" doesn't count where the text says "@TV Remote" and that is picked too.
    function pruneMentions(){const list=currentMentions(),encoded=encodeMentions($("draft").value,list),kept=list.filter(mention=>encoded.includes(mentionToken(mention)));if(kept.length!==list.length)setMentions(kept);renderMentionChips()}
    function removeMention(mention){const draft=$("draft"),token=mentionToken(mention);
      draft.value=plainMentions(encodeMentions(draft.value,currentMentions()).split(token+" ").join("").split(token).join(""));
      setMentions(currentMentions().filter(item=>!(item.id===mention.id&&item.label===mention.label)));renderMentionChips();draft.focus();syncMentions();setText($("mentionStatus"),`Removed mention ${mention.label}`)}
    function mentionOption(row,index){const option=document.createElement("div"),cmd=document.createElement("span"),name=document.createElement("span"),detail=mentionDetail(row);
      option.id=`mentionOption${index}`;option.className="slash-row mention-row";option.dataset.index=String(index);option.setAttribute("role","option");option.setAttribute("aria-selected","false");
      option.setAttribute("aria-label",[row.title,mentionDetail(row,true)].filter(Boolean).join(", "));cmd.className="slash-cmd";name.className="slash-name";name.textContent=row.title;cmd.append(name);option.append(cmd);
      if(detail){const node=document.createElement("span");node.className="slash-desc";node.textContent=detail;option.append(node)}
      option.onclick=()=>chooseMention(index);return option}
    function highlightMention(index){const draft=$("draft"),list=$("mentionList"),popover=$("mentionPopover");if(!mentionState.rows[index])index=-1;mentionState.highlighted=index;
      for(const option of list.children)option.setAttribute("aria-selected",String(option.dataset.index===String(index)));
      const active=index>=0?list.children[index]:null;if(!active){draft.removeAttribute("aria-activedescendant");return}
      draft.setAttribute("aria-activedescendant",active.id);const top=active.offsetTop,bottom=top+active.offsetHeight;
      if(top<popover.scrollTop)popover.scrollTop=top;else if(bottom>popover.scrollTop+popover.clientHeight)popover.scrollTop=bottom-popover.clientHeight}
    function placeMentionPopover(){const popover=$("mentionPopover");if(popover.classList.contains("hidden"))return;const rect=$("draft").getBoundingClientRect(),view=window.visualViewport;
      const top=view?view.offsetTop:0,bottom=view?view.offsetTop+view.height:innerHeight,below=bottom-rect.bottom-12,above=rect.top-top-12,upward=above>below&&below<200;
      const limit=matchMedia("(max-width:620px)").matches?(bottom-top)*0.4:320;popover.classList.toggle("above",upward);
      popover.style.maxHeight=`${Math.round(Math.max(88,Math.min(limit,upward?above:below)))}px`}
    function syncMentions(){const draft=$("draft"),popover=$("mentionPopover"),list=$("mentionList"),session=slashSession(),text=draft.value;
      const caret=draft.selectionStart===draft.selectionEnd?draft.selectionStart:null;
      let found=session?.supportsTabMentions&&token&&document.activeElement===draft&&caret!==null?mentionQuery(text,caret):null;if(found&&mentionPickedAt(text,found.at,currentMentions()))found=null;const place=found?`${session.id} ${found.at}`:null;
      if(mentionState.dismissed!==null&&mentionState.dismissed!==place)mentionState.dismissed=null;
      const candidates=found?mentionCandidates(session):[],rows=found?matchMentions(found.query,candidates):[];
      // A space with no match means the "@" was ordinary text.
      const visible=Boolean(found)&&candidates.length>0&&mentionState.dismissed!==place&&(rows.length>0||!/\\s/.test(found.query));
      popover.classList.toggle("hidden",!visible);mentionState.open=visible;
      draft.setAttribute("aria-controls",visible?"mentionList":"slashList");draft.setAttribute("aria-expanded",String(visible||slashState.open));
      if(!visible){if(mentionState.key!==null){Object.assign(mentionState,{key:null,signature:"",rows:[],highlighted:-1});list.replaceChildren();if(!slashState.open)draft.removeAttribute("aria-activedescendant");setText($("mentionStatus"),"")}return}
      const key=`${place} ${found.query}`,signature=key+"\\n"+rows.map(row=>`${row.id} ${row.title} ${mentionDetail(row)}`).join("\\n");
      if(mentionState.signature!==signature){const kept=mentionState.key===key&&mentionState.highlighted>=0?mentionState.rows[mentionState.highlighted]?.id:null;
        mentionState.rows=rows;mentionState.signature=signature;list.replaceChildren(...rows.map(mentionOption));popover.scrollTop=0;
        const index=kept?rows.findIndex(row=>row.id===kept):-1;mentionState.key=key;highlightMention(index>=0?index:rows.length?0:-1)}
      setText($("mentionInfo"),rows.length?"":`No open tab matches “${found.query}”`);$("mentionInfo").classList.toggle("hidden",rows.length>0);placeMentionPopover();
      setText($("mentionStatus"),rows.length?`${rows.length} tab${rows.length===1?"":"s"}`:"No matching tabs")}
    function chooseMention(index){const row=mentionState.rows[index],draft=$("draft");if(!row)return;const text=draft.value,caret=draft.selectionStart??text.length,found=mentionQuery(text,caret);if(!found)return;
      const label=uniqueMentionLabel(row,currentMentions()),rest=text.slice(caret),insert="@"+label+(rest.startsWith(" ")?"":" "),position=found.at+insert.length+(rest.startsWith(" ")?1:0);
      draft.value=text.slice(0,found.at)+insert+rest;draft.focus();draft.setSelectionRange(position,position);
      setMentions([...currentMentions().filter(item=>!(item.id===row.id&&item.label===label)),{id:row.id,label}]);renderMentionChips();syncMentions();setText($("mentionStatus"),`Mentioned ${row.title}`)}
    // Returns true when the open tab list consumed the key; Return and Tab pick, Escape closes it for this "@".
    function mentionKeydown(event){if(!mentionState.open||event.isComposing||event.altKey||event.ctrlKey||event.metaKey)return false;const rows=mentionState.rows;
      if(event.key==="ArrowDown"||event.key==="ArrowUp"){if(!rows.length)return false;event.preventDefault();const step=event.key==="ArrowDown"?1:-1,current=mentionState.highlighted;
        highlightMention(current<0?(step>0?0:rows.length-1):(current+step+rows.length)%rows.length);return true}
      if((event.key==="Tab"||event.key==="Enter")&&!event.shiftKey){if(mentionState.highlighted<0)return false;event.preventDefault();chooseMention(mentionState.highlighted);return true}
      if(event.key==="Escape"){event.preventDefault();const found=mentionQuery($("draft").value,$("draft").selectionStart);if(found&&selected)mentionState.dismissed=`${selected} ${found.at}`;syncMentions();return true}
      return false}
    $("draft").addEventListener("input",syncSlashCommands);
    $("draft").addEventListener("focus",()=>{const session=slashSession();if(session?.supportsBackendCommands&&token&&!slashCache.has(session.id))loadSlashCommands(session);syncSlashCommands()});
    $("draft").addEventListener("blur",()=>setTimeout(()=>{if(!slashPointer&&document.activeElement!==$("draft"))syncSlashCommands()},0));
    // Keeps the composer focused (and the touch keyboard up) while a row is clicked or tapped.
    $("slashPopover").addEventListener("mousedown",event=>event.preventDefault());$("slashPopover").addEventListener("pointerdown",()=>{slashPointer=true});
    for(const name of ["pointerup","pointercancel"])$("slashPopover").addEventListener(name,()=>setTimeout(()=>{slashPointer=false;if(document.activeElement!==$("draft"))syncSlashCommands()},300));
    addEventListener("resize",placeSlashPopover);window.visualViewport?.addEventListener("resize",placeSlashPopover);
    $("draft").addEventListener("input",()=>{pruneMentions();syncMentions()});
    $("draft").addEventListener("keyup",event=>{if(!["ArrowUp","ArrowDown","Enter","Tab","Escape","Shift"].includes(event.key))syncMentions()});
    $("draft").addEventListener("click",syncMentions);$("draft").addEventListener("focus",syncMentions);
    $("draft").addEventListener("blur",()=>setTimeout(()=>{if(!mentionPointer&&document.activeElement!==$("draft"))syncMentions()},0));
    $("mentionPopover").addEventListener("mousedown",event=>event.preventDefault());$("mentionPopover").addEventListener("pointerdown",()=>{mentionPointer=true});
    for(const name of ["pointerup","pointercancel"])$("mentionPopover").addEventListener(name,()=>setTimeout(()=>{mentionPointer=false;if(document.activeElement!==$("draft"))syncMentions()},300));
    addEventListener("resize",placeMentionPopover);window.visualViewport?.addEventListener("resize",placeMentionPopover);
    $("draft").onkeydown=event=>{if(mentionKeydown(event))return;if(slashKeydown(event))return;if(event.key==="Enter"&&!event.shiftKey){event.preventDefault();$("send").click()}};
    $("stop").onclick=()=>action("cancel");$("resume").onclick=()=>action("resume");$("newSession").onclick=async()=>{const data=await api("/api/v1/sessions",{method:"POST"});selectTab(data.session.id);refresh()};
    $("forget").onclick=async()=>{resetPersonalMascot();if(desktopState)await endDesktop();clearUIReloadState();localStorage.removeItem("cantripToken");artifactThumbs.clear();viewThumbs.clear();if($("artifactsPanel").open)$("artifactsPanel").close();historyCache.clear();clearMacImages();expandedHistory.clear();forceFullResync.clear();unreconciledSSEMessages.clear();tabDrafts.clear();tabMentionLists.clear();renderMentionChips();selected=null;$("draft").value="";token="";tokenHandoff=null;clusterForget();connection(false);pair(true);window.webkit?.messageHandlers?.cantripRemoteUnpair?.postMessage(null);window.cantripGateway?.unpair?.()};
    // Home Tasks: the task list, each workspace's records (grouped when its list declares a groupField) and record details.
    const appleEpochSeconds=978307200,workspaceGroupsKey="cantrip.workspaceGroups.",otherGroupID=String.fromCharCode(1)+"other";
    let tasksState=null;
    function homeNode(tag,className,text){const node=document.createElement(tag);if(className)node.className=className;if(text!==undefined)node.textContent=text;return node}
    function homeNoun(workspace,count){return count===1?workspace.recordLabel:(workspace.recordLabelPlural||`${workspace.recordLabel}s`)}
    function homeTime(seconds){return new Date((seconds+appleEpochSeconds)*1000).toLocaleString(undefined,{month:"short",day:"numeric",hour:"numeric",minute:"2-digit"})}
    function loadWorkspaceGroups(taskID){try{const value=JSON.parse(localStorage.getItem(workspaceGroupsKey+taskID)||"{}");return value&&typeof value==="object"?value:{}}catch{return {}}}
    function saveWorkspaceGroups(taskID,value){try{if(Object.keys(value).length)localStorage.setItem(workspaceGroupsKey+taskID,JSON.stringify(value));else localStorage.removeItem(workspaceGroupsKey+taskID)}catch{}}
    // Same rules as Cantrip Agent: explicit groups always show (0 when empty), one-per-option sections and Other only
    // with records, records keep their saved order, and a search keeps only sections with matches.
    function workspaceSections(workspace,records,searching){const key=workspace.list?.groupField;if(!key)return null;
      const explicit=workspace.list.groups,options=workspace.fields.find(field=>field.key===key)?.options||[];
      const groups=explicit||options.map(option=>({title:option,values:[option]})),index=new Map();
      groups.forEach((group,position)=>{for(const value of group.values)if(!index.has(value))index.set(value,position)});
      const buckets=groups.map(()=>[]),other=[];
      for(const record of records){const position=index.get(record.values[key]);if(position===undefined)other.push(record);else buckets[position].push(record)}
      let sections=groups.map((group,position)=>({id:group.title,title:group.title,records:buckets[position],startsCollapsed:group.collapsed===true}));
      if(!explicit)sections=sections.filter(section=>section.records.length);
      if(other.length)sections.push({id:otherGroupID,title:"Other",records:other,startsCollapsed:false});
      return searching?sections.filter(section=>section.records.length):sections}
    function formatHomeValue(field,value){if(value===undefined||value===null||value==="")return "—";
      if(field.kind==="boolean")return value==="true"?"Yes":"No";
      if(field.kind==="date"){const parts=/^([0-9]{4})-([0-9]{2})-([0-9]{2})$/.exec(value);return parts?new Date(+parts[1],+parts[2]-1,+parts[3]).toLocaleDateString(undefined,{month:"short",day:"numeric",year:"numeric"}):value}
      if(field.kind==="dateTime"){const date=new Date(value);return isNaN(date)?value:date.toLocaleString(undefined,{month:"short",day:"numeric",year:"numeric",hour:"numeric",minute:"2-digit"})}
      return value}
    function badgeTone(value){const text=value.trim().toLowerCase();
      return text.includes("reject")||text.includes("declin")?"rejected":text.includes("offer")?"offer":text==="applied"||text==="application received"?"applied":""}
    function openTasks(){closeTasks();tasksState={token,taskID:null,tasks:[],workspaceCards:{},recordCards:new Map(),revision:null,loaded:false,failed:false,loading:false,openRecords:new Set(),
        views:[],viewsRevision:null,viewsSupported:false,viewsLoading:false,viewID:null,view:null,viewFailed:false,viewFetchedAt:0,
        upcoming:null,upcomingRevision:null,upcomingLoading:false,upcomingUnsupported:false,upcomingShowAll:false,upcomingBusy:null,upcomingNote:"",upcomingNoteTimer:null,upcomingGeneration:0,decisions:null,decisionsRevision:null,decisionsLoading:false,decisionsUnsupported:false,decisionsBusy:null,goals:null,goalsRevision:null,goalsLoading:false,goalsUnsupported:false,goalsBusy:null,leases:null,leaseDefinitions:[],leaseMemory:null,leasesRevision:null,leasesLoading:false,leasesUnsupported:false,leasesBusy:null,triggers:null,triggersLoading:false,triggersUnsupported:false,triggersBusy:null,
        timer:setInterval(()=>{loadTasks();refreshOpenRecordCards()},10000)};
      $("tasksSearch").value="";setText($("tasksError"),"");renderTasks();$("tasksPanel").showModal();loadTasks()}
    function closeTasks(){if(tasksState){clearInterval(tasksState.timer);clearTimeout(tasksState.upcomingNoteTimer)}tasksState=null}
    async function loadTasks(){const state=tasksState;if(!state||state.loading)return;state.loading=true;loadUpcoming();loadDecisions();loadGoals();loadLeases();loadTriggers();
      // Live run cards (forecasts the Mac keeps current) come as stored; loadLiveCards has their current versions.
      try{const data=await api("/api/v1/home/tasks?liveCards=separate"+(state.loaded&&state.revision?`&revision=${encodeURIComponent(state.revision)}`:""));if(state!==tasksState)return;state.failed=false;
        if(data.unchanged){setText($("tasksError"),"");if(state.viewsSupported)loadViews();loadLiveCards(state);return}
        setText($("tasksError"),data.error||"");if(data.supportsViews===true)state.viewsSupported=true;
        if(!state.loaded||data.revision!==state.revision){state.revision=data.revision;state.tasks=data.tasks||[];state.workspaceCards=data.workspaceCards||{};state.loaded=true;renderTasks()}
        if(state.viewsSupported)loadViews();loadLiveCards(state)}
      catch(error){if(state===tasksState){setText($("tasksError"),`Couldn't load tasks: ${error.message}`);if(!state.loaded){state.loaded=true;state.failed=true;renderTasks()}}}
      finally{state.loading=false}}
    function liveCardsNeeded(state){const window=(state.liveCards?.liveWindow||86400)*1000;
      return state.tasks.some(task=>{const run=task.runs?.[0];return run&&Date.now()-(run.finishedAt+appleEpochSeconds)*1000<window&&Array.isArray(run.cards)&&run.cards.some(card=>card?.live===true)})}
    // A latest run's cards: each live one as the Mac last rebuilt it, marked updating while it's out of date
    // (or not fetched yet) so an old forecast never reads as current.
    function shownRunCards(run){const cards=Array.isArray(run?.cards)?run.cards:[],live=tasksState?.liveCards,now=Date.now();
      const kept=now-(run.finishedAt+appleEpochSeconds)*1000<(live?.liveWindow||86400)*1000,staleAfter=(live?.staleAfter||900)*1000;
      return cards.map(card=>{if(card?.live!==true)return card;const current=live?.cards.get(`${run.id}/${card.id}`)||card,updated=new Date(current.source?.updatedAt||"").getTime();
        return {...current,updating:kept&&(Number.isNaN(updated)||now-updated>=staleAfter)}})}
    function liveCardsShown(state){return state.tasks.map(task=>shownRunCards(task.runs?.[0]).filter(card=>card?.updating).map(card=>card.id).join(",")).join("|")}
    async function loadLiveCards(state){if(state.liveLoading||!liveCardsNeeded(state))return;state.liveLoading=true;
      try{const live=state.liveCards,data=await api("/api/v1/home/live-cards"+(live?.revision?`?revision=${encodeURIComponent(live.revision)}`:""));if(state!==tasksState)return;
        if(!data.unchanged&&Array.isArray(data.cards)){const cards=new Map();for(const entry of data.cards)if(entry?.runID&&entry.card?.id)cards.set(`${entry.runID}/${entry.card.id}`,entry.card);
          state.liveCards={revision:data.revision,staleAfter:data.staleAfter||900,liveWindow:data.liveWindow||86400,cards};state.liveShownKey=liveCardsShown(state);renderTasks();return}
        // Unchanged, but a card may have gone out of date since it was drawn.
        const shown=liveCardsShown(state);if(shown!==state.liveShownKey){state.liveShownKey=shown;renderTasks()}}
      catch{}finally{state.liveLoading=false}}
    // Polling re-renders in place: scroll, open records, collapsed sections and the focused row survive.
    function renderTasks(){const state=tasksState;if(!state)return;const panel=$("tasksPanel"),body=$("tasksBody");
      if(state.viewID){const summary=state.view?.view||state.views.find(item=>item.id===state.viewID),focused=document.activeElement?.closest?.("#tasksBody [data-focus-key]")?.dataset.focusKey,scroll=panel.scrollTop;
        $("tasksBack").classList.remove("hidden");panel.classList.remove("views-wide");setText($("tasksTitle"),summary?.name||"View");$("tasksSearch").classList.add("hidden");body.replaceChildren(viewScreen(state));panel.scrollTop=scroll;
        if(focused)Array.from(body.querySelectorAll("[data-focus-key]")).find(node=>node.dataset.focusKey===focused)?.focus();return}
      let task=state.taskID?state.tasks.find(item=>item.id===state.taskID):null;if(state.taskID&&!task&&state.loaded&&!state.failed)state.taskID=null;
      const workspace=task?.workspace,focused=document.activeElement?.closest?.("#tasksBody [data-focus-key]")?.dataset.focusKey,scroll=panel.scrollTop;
      $("tasksBack").classList.toggle("hidden",!task);setText($("tasksTitle"),task?task.title:"Tasks");
      $("tasksSearch").classList.toggle("hidden",!workspace?.records?.length);if(workspace)$("tasksSearch").placeholder=`Search ${homeNoun(workspace,2)}`;
      // The list with views widens the panel so the grid gets more columns (until views load, as it was last time).
      const viewsKnown=state.loaded&&(!state.viewsSupported||state.viewsRevision!==null);if(viewsKnown&&!task)lastViewsWide=state.viewsSupported&&state.views.length>0;
      panel.classList.toggle("views-wide",!task&&(viewsKnown?state.viewsSupported&&state.views.length>0:lastViewsWide));
      body.replaceChildren(task?(workspace?workspaceView(task):taskDetailView(task)):taskListView(state));panel.scrollTop=scroll;
      if(focused)Array.from(body.querySelectorAll("[data-focus-key]")).find(node=>node.dataset.focusKey===focused)?.focus();
      if(!task)loadViewThumbs()}
    function showTask(id){if(!tasksState)return;const previous=tasksState.taskID;tasksState.taskID=id;tasksState.openRecords.clear();$("tasksSearch").value="";setText($("tasksStatus"),"");renderTasks();$("tasksPanel").scrollTop=0;
      if(id)$("tasksTitle").focus();else Array.from($("tasksBody").querySelectorAll("[data-focus-key]")).find(node=>node.dataset.focusKey===`task:${previous}`)?.focus()}
    function taskListView(state){if(!state.loaded)return homeNode("p","muted tasks-empty","Loading tasks…");
      const views=viewListSection(state),decisions=decisionsSection(state),goals=goalsSection(state),leases=leasesSection(state),triggers=triggersSection(state),upcoming=upcomingSection(state),emptyText=state.failed?"Tasks are unavailable right now.":"No tasks yet. Ask Cantrip Home to track or schedule something.";
      if(!views&&!decisions&&!goals&&!leases&&!triggers&&!upcoming){if(!state.tasks.length)return homeNode("p","muted tasks-empty",emptyText);const list=homeNode("ul","task-list");taskListItems(state,list);return list}
      const box=homeNode("div"),collapsed=homeSectionCollapsed("tasks"),body=homeNode(state.tasks.length?"ul":"div",state.tasks.length?"task-list":"");
      if(!collapsed){if(state.tasks.length)taskListItems(state,body);else body.append(homeNode("p","muted tasks-empty",emptyText))}
      box.append(...[views,decisions,goals,leases,triggers,upcoming].filter(Boolean),homeSection("tasks","Tasks",state.tasks.length,"task",body));return box}
    function taskListItems(state,list){
      for(const task of state.tasks){const item=homeNode("li"),card=homeNode("button","task-card");card.type="button";card.dataset.focusKey=`task:${task.id}`;
        const meta=[task.hasSchedule===false?"No schedule":task.enabled?task.schedule.summary:`Paused · ${task.schedule.summary}`];
        if(task.workspace)meta.push(`${task.workspace.records.length} ${homeNoun(task.workspace,task.workspace.records.length)}`);
        if(task.model)meta.push(task.model);if(task.state==="running")meta.push("Running now");
        card.append(homeNode("strong","task-title",task.title),homeNode("span","task-meta",meta.join(" · ")));
        if(task.runs?.[0]?.summary)card.append(homeNode("span","task-run",task.runs[0].summary));
        card.onclick=()=>showTask(task.id);item.append(card);list.append(item)}}
    // Upcoming (docs/cantrip-home.md "Upcoming"): everything set to run later, in the Mac's order and groups. Cancel, Stop and Pause
    // ask first with the Mac's own question; Resume acts at once. The section shows only when the Mac serves the list.
    const upcomingGroups=[["next","Next up"],["waiting","Waiting"],["repeating","Repeating"],["paused","Paused"]],upcomingNextLimit=6;
    function upcomingSections(items,showAll){const known=new Set(upcomingGroups.map(([id])=>id));
      return upcomingGroups.map(([id,title])=>{const all=items.filter(item=>(known.has(item?.group)?item.group:"next")===id);
        return {id,title,total:all.length,items:id==="next"&&!showAll?all.slice(0,upcomingNextLimit):all}}).filter(section=>section.total)}
    function upcomingDay(date,timeZone){const parts=new Intl.DateTimeFormat("en-US",{timeZone,year:"numeric",month:"numeric",day:"numeric"}).formatToParts(date),part=type=>Number(parts.find(item=>item.type===type)?.value);
      return Date.UTC(part("year"),part("month")-1,part("day"))/86400000}
    // nextRunAt (Unix seconds) in the viewer's locale, relative to today: "Today 10:35 PM", "Tomorrow 3:00 AM", "Friday 9:50 AM", "Nov 28, 9:50 AM".
    function upcomingWhen(seconds,now=new Date(),locale=undefined,timeZone=undefined){const date=new Date(Number(seconds)*1000);if(seconds===null||seconds===undefined||isNaN(date))return "";
      const days=Math.round(upcomingDay(date,timeZone)-upcomingDay(now,timeZone)),time=date.toLocaleTimeString(locale,{timeZone,hour:"numeric",minute:"2-digit"});
      if(days===0)return `Today ${time}`;if(days===1)return `Tomorrow ${time}`;if(days===-1)return `Yesterday ${time}`;
      if(days>1&&days<7)return `${date.toLocaleDateString(locale,{timeZone,weekday:"long"})} ${time}`;
      const year=value=>new Intl.DateTimeFormat("en-US",{timeZone,year:"numeric"}).format(value);
      return `${date.toLocaleDateString(locale,{timeZone,month:"short",day:"numeric",...(year(date)===year(now)?{}:{year:"numeric"})})}, ${time}`}
    // The row's second line: when (or the schedule when there's no time), then the schedule and who set it up, each once.
    function upcomingMeta(item,now,locale,timeZone){const when=upcomingWhen(item.nextRunAt,now,locale,timeZone),parts=[when||item.schedule,when?item.schedule:null,item.owner];
      return parts.filter((part,index)=>part&&parts.indexOf(part)===index).join(" · ")}
    function upcomingAction(item){if(item.canResume===true)return {path:"resume",label:"Resume"};return item.cancelLabel?{path:"cancel",label:item.cancelLabel}:null}
    function upcomingSection(state){const items=state.upcoming;if(!Array.isArray(items))return null;const body=homeNode("div","upcoming-body");
      if(!homeSectionCollapsed("upcoming")){if(state.upcomingNote)body.append(homeNode("p","upcoming-note",state.upcomingNote));
        if(!items.length)body.append(homeNode("p","muted upcoming-empty","Nothing scheduled"));
        for(const section of upcomingSections(items,state.upcomingShowAll)){const group=homeNode("div","upcoming-group"),heading=homeNode("h4","upcoming-group-title",section.title),list=homeNode("ul","upcoming-list");
          heading.id=`upcomingGroup-${section.id}`;list.setAttribute("aria-labelledby",heading.id);for(const item of section.items)list.append(upcomingRow(state,item));group.append(heading,list);
          if(section.items.length<section.total){const more=homeNode("button","control upcoming-more",`Show all ${section.total}`);more.type="button";more.dataset.focusKey="upcoming-more";
            more.setAttribute("aria-label",`Show all ${section.total} in ${section.title}`);
            more.onclick=()=>{state.upcomingShowAll=true;renderTasks();$("tasksBody").querySelectorAll(`#upcomingGroup-${section.id} + .upcoming-list > li`)[section.items.length]?.focus()};group.append(more)}
          body.append(group)}}
      return homeSection("upcoming","Upcoming",items.length,"item",body,true)}
    function upcomingRow(state,item){const row=homeNode("li","upcoming-row"),text=homeNode("div","upcoming-text"),action=upcomingAction(item);row.tabIndex=-1;row.dataset.focusKey=`upcoming-row:${item.id}`;
      text.append(homeNode("strong","upcoming-title",item.title||"Untitled"),homeNode("span","upcoming-meta",upcomingMeta(item)));if(item.detail)text.append(homeNode("span","upcoming-detail",item.detail));row.append(text);
      if(action){const button=homeNode("button","control upcoming-action",action.label);button.type="button";button.dataset.focusKey=`upcoming:${item.id}`;button.setAttribute("aria-label",`${action.label} ${item.title||"Untitled"}`);
        if(state.upcomingBusy===item.id){button.setAttribute("aria-disabled","true");button.setAttribute("aria-busy","true")}
        button.onclick=()=>{if(tasksState?.upcomingBusy)return;if(action.path==="resume")runUpcoming(item,action);else confirmUpcoming(item,action,button)};row.append(button)}
      return row}
    // A poll that started before a Cancel or Resume answered never puts the old list back (upcomingGeneration).
    async function loadUpcoming(){const state=tasksState;if(!state||state.upcomingLoading||state.upcomingUnsupported)return;state.upcomingLoading=true;const generation=state.upcomingGeneration;
      try{const data=await api("/api/v1/home/upcoming"+(state.upcomingRevision?`?revision=${encodeURIComponent(state.upcomingRevision)}`:""));if(state!==tasksState||data.unchanged||generation!==state.upcomingGeneration)return;
        if(applyUpcoming(state,data)&&!state.taskID&&!state.viewID)renderTasks()}
      catch(error){if(state===tasksState&&(error.status===404||error.status===405))state.upcomingUnsupported=true}
      finally{state.upcomingLoading=false}}
    function applyUpcoming(state,data){if(!Array.isArray(data?.items))return false;state.upcoming=data.items.filter(item=>item&&typeof item.id==="string");state.upcomingRevision=data.revision||null;return true}
    // The same dialog as a view's buttons: the Mac's question, the item's own label, and Keep (focused first).
    function confirmUpcoming(item,action,control){const dialog=$("viewConfirm"),message=$("viewConfirmMessage"),keep=$("viewConfirmCancel");
      setText($("viewConfirmTitle"),item.confirm||`${action.label} “${item.title||"Untitled"}”?`);setText(message,"");message.hidden=true;$("viewConfirmGo").textContent=action.label;keep.textContent="Keep";dialog.returnValue="";
      dialog.onclose=()=>{dialog.onclose=null;keep.textContent="Cancel";if(control.isConnected)control.focus();if(dialog.returnValue==="go")runUpcoming(item,action)};dialog.showModal();keep.focus()}
    async function runUpcoming(item,action){const state=tasksState;if(!state||state.upcomingBusy)return;const order=(state.upcoming||[]).map(entry=>entry.id);
      state.upcomingBusy=item.id;setText($("tasksError"),"");renderTasks();
      try{const data=await api(`/api/v1/home/upcoming/${action.path}`,{method:"POST",body:JSON.stringify({id:item.id})});if(state!==tasksState)return;
        state.upcomingGeneration++;applyUpcoming(state,data);showUpcomingNote(state,data.message||"")}
      catch(error){if(state===tasksState)setText($("tasksError"),`Couldn't ${action.label.toLowerCase()} “${item.title||"Untitled"}”: ${error.message}`)}
      finally{if(state===tasksState){state.upcomingBusy=null;if(!state.taskID&&!state.viewID){renderTasks();const body=$("tasksBody");
        // Its button keeps focus when it's still drawn; else its row, else the next row still drawn (a cancelled step leaves,
        // a resumed task may move past Show all), else the heading.
        if(!body.contains(document.activeElement)){const rows=new Map(Array.from(body.querySelectorAll(".upcoming-row")).map(node=>[node.dataset.focusKey.slice(13),node]));
          (rows.get(item.id)||rows.get(order.slice(order.indexOf(item.id)+1).find(id=>rows.has(id)))||body.querySelector('[data-focus-key="section:upcoming"]'))?.focus()}}}}}
    // The Mac's message shows for a few seconds; the status region reads it out.
    function showUpcomingNote(state,message){clearTimeout(state.upcomingNoteTimer);state.upcomingNote=message;setText($("tasksStatus"),message);
      state.upcomingNoteTimer=message?setTimeout(()=>{if(state!==tasksState)return;state.upcomingNote="";if(!state.taskID&&!state.viewID)renderTasks()},6000):null}
    __AUTONOMY_WEB_SCRIPT__
    __HARNESS_WEB_SCRIPT__
    // Views (docs/views.md): Home's saved screens, pinned first, as a grid of thumbnails. Cantrip sends each as a card built from its sources.
    // Each Views/Goals/Leases/Upcoming/Tasks heading collapses its section; this browser remembers it ("1" collapsed).
    const homeSectionKeys={views:"cantrip.home.views.collapsed",decisions:"cantrip.home.decisions.collapsed",goals:"cantrip.home.goals.collapsed",leases:"cantrip.home.leases.collapsed",upcoming:"cantrip.home.upcoming.collapsed",tasks:"cantrip.home.tasks.collapsed"},viewThumbs=new Map(),viewThumbsLoading=new Set();
    let viewsGridWidth=0,viewsGridObserver=null,lastViewsWide=false;
    function homeSectionCollapsed(name){try{return localStorage.getItem(homeSectionKeys[name])==="1"}catch{return false}}
    function setHomeSectionCollapsed(name,collapsed){try{localStorage.setItem(homeSectionKeys[name],collapsed?"1":"0")}catch{}}
    function homeSection(name,title,count,noun,body,alwaysCount=false){const collapsed=homeSectionCollapsed(name),section=homeNode("div",`home-section ${name}-section`),heading=homeNode("h3","home-section-heading"),toggle=homeNode("button","home-section-toggle"),chevron=homeNode("span","home-section-chevron");
      toggle.type="button";toggle.dataset.focusKey=`section:${name}`;toggle.setAttribute("aria-expanded",String(!collapsed));toggle.setAttribute("aria-controls",`${name}SectionBody`);toggle.setAttribute("aria-label",`${title}, ${count} ${count===1?noun:noun+"s"}`);
      chevron.setAttribute("aria-hidden","true");chevron.innerHTML="<svg viewBox='0 0 24 24' fill='none' stroke='currentColor' stroke-width='2.5' stroke-linecap='round' stroke-linejoin='round'><path d='m9 18 6-6-6-6'/></svg>";
      toggle.append(chevron,homeNode("span","home-section-title",title));if(collapsed||alwaysCount)toggle.append(homeNode("span","home-section-count",`· ${count}`));
      toggle.onclick=()=>{setHomeSectionCollapsed(name,!homeSectionCollapsed(name));renderTasks();$("tasksBody").querySelector(`[data-focus-key="section:${name}"]`)?.focus()};
      body.id=`${name}SectionBody`;body.hidden=collapsed;heading.append(toggle);section.append(heading,body);return section}
    // One column count on every client: columns at least 160 wide under 600, else 240, 12 apart, 1 to 6 of them.
    function viewsGridColumns(width){const gap=12,min=width<600?160:240;return Math.max(1,Math.min(6,Math.floor((width+gap)/(min+gap))))}
    function applyViewsGrid(grid,width){if(!(width>0))return;grid.style.gridTemplateColumns=`repeat(${viewsGridColumns(width)},minmax(0,1fr))`;grid.classList.toggle("narrow",width<600)}
    // A thumbnail's preview: up to 2 stats and the first chart, else the first table, list or key-value block (3 rows), outside
    // the tabs after the first (the card is flat: a tabs block owns the next tabs[i].count blocks per tab in turn).
    function viewPreviewBlocks(card){const blocks=Array.isArray(card?.blocks)?card.blocks:[],visible=[];
      for(let i=0;i<blocks.length;i++){const block=blocks[i];if(!block||typeof block!=="object")continue;
        if(block.type==="tabs"){const counts=(Array.isArray(block.tabs)?block.tabs:[]).map(tab=>Math.max(0,Math.floor(Number(tab?.count)||0)));
          for(const child of blocks.slice(i+1,i+1+(counts[0]||0)))if(child&&typeof child==="object"&&child.type!=="tabs")visible.push(child);
          i+=counts.reduce((sum,count)=>sum+count,0);continue}
        visible.push(block)}
      const stats=visible.filter(block=>block.type==="stat").slice(0,2),chart=visible.find(block=>block.type==="chart");
      if(stats.length||chart)return visible.filter(block=>stats.includes(block)||block===chart);
      const other=visible.find(block=>block.type==="table"||block.type==="list"||block.type==="keyValue");if(!other)return [];
      const rows=other.type==="table"?"tableRows":other.type==="list"?"items":"rows";return [{...other,[rows]:(Array.isArray(other[rows])?other[rows]:[]).slice(0,3)}]}
    // Fetch a thumbnail's view again only when it changed on the Mac or its refreshAfter passed (30 s after a failure).
    function viewThumbDue(entry,summary,now){if(!entry)return true;if(entry.failed)return now-entry.fetchedAt>=30000;const seen=entry.data?.view;
      if(!seen||((seen.updatedAt??null)!==(summary?.updatedAt??null)||(seen.refreshedAt??null)!==(summary?.refreshedAt??null)))return true;
      const after=Number(entry.data?.refreshAfter);return now-entry.fetchedAt>=(after>0?after:30)*1000}
    function rememberViewThumb(data){const id=data?.view?.id;if(!id||!data.card)return;viewThumbs.set(id,{data,fetchedAt:Date.now(),failed:false});
      if(tasksState)tasksState.views=tasksState.views.map(item=>item.id===id?{...item,...data.view}:item)}
    function viewThumbsShowing(state){return Boolean(state&&state===tasksState&&state.viewsSupported&&state.views.length&&!state.taskID&&!state.viewID&&$("tasksPanel").open&&!homeSectionCollapsed("views"))}
    // While the grid shows: at most 2 requests at a time, never a refresh.
    function loadViewThumbs(){const state=tasksState;if(!viewThumbsShowing(state))return;const now=Date.now();
      for(const view of state.views){if(viewThumbsLoading.size>=2)break;if(!viewThumbsLoading.has(view.id)&&viewThumbDue(viewThumbs.get(view.id),view,now))loadViewThumb(view.id)}}
    async function loadViewThumb(id){viewThumbsLoading.add(id);const requestToken=token;
      try{const data=await api(`/api/v1/home/views/${encodeURIComponent(id)}`);if(requestToken===token)rememberViewThumb(data)}
      catch{if(requestToken===token)viewThumbs.set(id,{data:viewThumbs.get(id)?.data||null,fetchedAt:Date.now(),failed:true})}
      finally{viewThumbsLoading.delete(id);if(requestToken===token){updateViewThumb(id);loadViewThumbs()}}}
    function viewSecondLine(view){if(view.subtitle)return view.subtitle;const updated=new Date(view.refreshedAt||view.updatedAt||"");return isNaN(updated)?"":`Updated ${updated.toLocaleTimeString([],{hour:"numeric",minute:"2-digit"})}`}
    function viewLabel(view){const problems=Array.isArray(view.problems)?view.problems.length:0;
      return [view.name,view.pinned?"Pinned":null,view.private?"Private":null,viewSecondLine(view),view.refreshing?"Refreshing":null,problems?`${problems} ${problems===1?"problem":"problems"}`:null].filter(Boolean).join(", ")}
    function viewThumb(view){const item=homeNode("li"),card=homeNode("div","view-thumb"),open=homeNode("button","view-thumb-open");card.dataset.viewId=view.id;
      open.type="button";open.dataset.focusKey=`view:${view.id}`;open.onclick=()=>showView(view.id);card.append(homeNode("div"),open);fillViewThumb(card,view);item.append(card);return item}
    // The thumbnail's text and preview (the card renderer at 60%, inert and hidden from assistive tech); the open button stays, keeping focus.
    function fillViewThumb(card,view){const body=homeNode("div","view-thumb-body"),top=homeNode("div","view-thumb-top"),preview=homeNode("div","view-thumb-preview"),detail=viewThumbs.get(view.id)?.data?.card;
      body.setAttribute("aria-hidden","true");preview.inert=true;
      top.append(cardIcon(view.icon,null,"view-thumb-icon")||cardIcon("square.grid.2x2",null,"view-thumb-icon"),homeNode("span","view-thumb-name",view.name||"View"));
      if(view.pinned)top.append(cardIcon("pin.fill",null,"view-thumb-badge"));if(view.private)top.append(cardIcon("lock.fill",null,"view-thumb-badge"));
      if(detail&&Array.isArray(detail.blocks)){const blocks=viewPreviewBlocks(detail);if(blocks.length){const scale=homeNode("div","view-thumb-scale");appendCards(scale,[{version:detail.version,id:detail.id,type:detail.type,blocks}],`thumb:${view.id}`);preview.append(scale)}}
      else preview.classList.add("placeholder");
      body.append(top,homeNode("div","view-thumb-sub",viewSecondLine(view)||"View"),preview);
      const problem=Array.isArray(view.problems)?view.problems[0]:null;if(view.refreshing)body.append(homeNode("div","view-thumb-note","Refreshing…"));else if(problem)body.append(homeNode("div","view-thumb-note warning",problem));
      card.firstElementChild.replaceWith(body);card.querySelector(".view-thumb-open").setAttribute("aria-label",viewLabel(view))}
    function updateViewThumb(id){const state=tasksState,view=state?.views.find(item=>item.id===id);if(!view||state.taskID||state.viewID)return;
      const card=Array.from($("tasksBody").querySelectorAll(".view-thumb")).find(node=>node.dataset.viewId===id);if(card)fillViewThumb(card,view)}
    function viewListSection(state){const views=state.views||[];if(!state.viewsSupported||!views.length)return null;
      const grid=homeNode("ul","views-grid");grid.setAttribute("aria-label","Views");
      if(!homeSectionCollapsed("views")){for(const view of views)grid.append(viewThumb(view));applyViewsGrid(grid,viewsGridWidth||$("tasksBody").clientWidth-28);
        viewsGridObserver??=new ResizeObserver(entries=>{for(const entry of entries){const width=entry.contentBoxSize?.[0]?.inlineSize??entry.contentRect.width;if(width>0){viewsGridWidth=width;applyViewsGrid(entry.target,width)}}});
        viewsGridObserver.disconnect();viewsGridObserver.observe(grid)}
      return homeSection("views","Views",views.length,"view",grid)}
    async function loadViews(){const state=tasksState;if(!state||state.viewsLoading)return;state.viewsLoading=true;
      try{const data=await api("/api/v1/home/views"+(state.viewsRevision?`?revision=${encodeURIComponent(state.viewsRevision)}`:""));if(state!==tasksState)return;
        if(!data.unchanged){state.viewsRevision=data.revision;state.views=Array.isArray(data.views)?data.views:[];if(!state.taskID)renderTasks()}
        if(state.viewID&&Date.now()-state.viewFetchedAt>=(state.view?.refreshAfter||30)*1000)loadView();loadViewThumbs()}
      catch{}finally{state.viewsLoading=false}}
    async function loadView(){const state=tasksState,id=state?.viewID;if(!id)return;state.viewFetchedAt=Date.now();
      try{const data=await api(`/api/v1/home/views/${encodeURIComponent(id)}`);if(state!==tasksState||state.viewID!==id)return;state.view=data;state.viewFailed=false;rememberViewThumb(data);renderTasks()}
      catch(error){if(state===tasksState&&state.viewID===id){state.viewFailed=true;setText($("tasksError"),`Couldn't load the view: ${error.message}`);renderTasks()}}}
    function showView(id){const state=tasksState;if(!state)return;const previous=state.viewID;state.viewID=id;state.view=null;state.viewFailed=false;state.taskID=null;
      setText($("tasksStatus"),"");setText($("tasksError"),"");renderTasks();$("tasksPanel").scrollTop=0;
      if(id){loadView();$("tasksTitle").focus()}else Array.from($("tasksBody").querySelectorAll("[data-focus-key]")).find(node=>node.dataset.focusKey===`view:${previous}`)?.focus()}
    function viewScreen(state){const box=homeNode("div","view-screen"),summary=state.view?.view||state.views.find(item=>item.id===state.viewID),bar=homeNode("div","view-toolbar");
      const refresh=homeNode("button","control","Refresh"),pin=homeNode("button","control",summary?.pinned?"Unpin":"Pin"),remove=homeNode("button","control","Delete");
      for(const [control,key] of [[refresh,"refresh"],[pin,"pin"],[remove,"delete"]]){control.type="button";control.dataset.focusKey=`view-${key}`}
      refresh.onclick=()=>refreshView(state.viewID,refresh);pin.onclick=()=>pinView(state.viewID,!summary?.pinned);remove.onclick=()=>deleteView(state.viewID,summary?.name||"this view");
      bar.append(refresh,pin,remove);box.append(bar);
      if(summary?.private)box.append(homeNode("p","muted view-note","Private: it reads a private source, refreshes on your Mac only, and no model reads its values."));
      if(summary?.refreshing)box.append(homeNode("p","muted view-note","Refreshing…"));
      if(!state.view?.card)box.append(homeNode("p","muted tasks-empty",state.viewFailed?"This view is unavailable right now.":"Loading view…"));
      else{const holder=homeNode("div","view-card");appendCards(holder,[state.view.card],`view:${state.viewID}`,{viewID:state.viewID});box.append(holder)}
      return box}
    async function refreshView(id,control){const state=tasksState;control?.setAttribute("aria-busy","true");setText($("tasksStatus"),"Refreshing…");
      try{const data=await api(`/api/v1/home/views/${encodeURIComponent(id)}/refresh`,{method:"POST",body:"{}"});if(state!==tasksState||state.viewID!==id)return;
        state.view=data;state.viewFetchedAt=Date.now();rememberViewThumb(data);renderTasks();setText($("tasksStatus"),"Refreshed.")}
      catch(error){setText($("tasksError"),`Couldn't refresh the view: ${error.message}`)}finally{control?.removeAttribute("aria-busy")}}
    async function pinView(id,pinned){const state=tasksState;
      try{const data=await api(`/api/v1/home/views/${encodeURIComponent(id)}/pin`,{method:"POST",body:JSON.stringify({pinned})});if(state!==tasksState)return;
        if(state.view)state.view.view=data;state.views=state.views.map(item=>item.id===id?data:item);state.viewsRevision=null;renderTasks();setText($("tasksStatus"),pinned?"Pinned.":"Unpinned.")}
      catch(error){setText($("tasksError"),`Couldn't ${pinned?"pin":"unpin"} the view: ${error.message}`)}}
    async function deleteView(id,name){if(!confirm(`Delete ${name}? It disappears from every device; its sources don't change.`))return;const state=tasksState;
      try{await api(`/api/v1/home/views/${encodeURIComponent(id)}`,{method:"DELETE"});if(state!==tasksState)return;state.views=state.views.filter(item=>item.id!==id);state.viewsRevision=null;showView(null);setText($("tasksStatus"),`Deleted ${name}.`)}
      catch(error){setText($("tasksError"),`Couldn't delete the view: ${error.message}`)}}
    // A view's button runs on the Mac only after this confirmation (POST …/actions/<id> with confirmed: true).
    function confirmViewAction(viewID,button,control){const dialog=$("viewConfirm"),message=$("viewConfirmMessage");setText($("viewConfirmTitle"),button.confirmTitle||button.label);
      setText(message,button.confirmMessage||"");message.hidden=!button.confirmMessage;$("viewConfirmGo").textContent=button.label;dialog.returnValue="";
      dialog.onclose=()=>{dialog.onclose=null;if(control.isConnected)control.focus();if(dialog.returnValue==="go")runViewAction(viewID,button)};dialog.showModal();$("viewConfirmCancel").focus()}
    async function runViewAction(viewID,button){const state=tasksState;setText($("tasksError"),"");
      try{const data=await api(`/api/v1/home/views/${encodeURIComponent(viewID)}/actions/${encodeURIComponent(button.id)}`,{method:"POST",body:JSON.stringify({confirmed:true})});
        if(data.result==="open"){const url=cardURL(data.url);if(url&&!/^tel:/i.test(url))window.open(url,"_blank","noopener,noreferrer")}
        else if(data.result==="record"&&state===tasksState){state.viewID=null;state.view=null;showTask(data.taskID);if(data.recordID){state.openRecords.add(data.recordID);renderTasks()}}
        else if(data.result==="refreshed"&&state===tasksState&&state.viewID===viewID){state.view=data;state.viewFetchedAt=Date.now();rememberViewThumb(data);renderTasks()}
        else if(data.result==="sent"){$("tasksPanel").close();const home=sessionItems.find(item=>item.isCantripHome);if(home&&selected!==home.id){selectTab(home.id);renderedPayload="";renderProgress(home);refresh()}}
        setText($("tasksStatus"),data.message||(data.result==="refreshed"?"Refreshed.":""))}
      catch(error){setText($("tasksError"),`Couldn't ${button.label}: ${error.message}`)}}
    function taskDetailView(task){const view=homeNode("div","task-detail"),facts=homeNode("dl","task-facts");
      const fact=(label,value)=>{if(value)facts.append(homeNode("dt","",label),homeNode("dd","",value))};
      fact("Schedule",task.hasSchedule===false?"No schedule":task.schedule.summary);fact("Status",!task.enabled?"Paused":task.state==="running"?"Running now":"On");
      fact("Model",(task.model||"Home's model")+(task.effort?` · ${task.effort} effort`:""));
      if(task.enabled&&task.nextRunAt!==null&&task.nextRunAt!==undefined)fact("Next run",homeTime(task.nextRunAt));
      view.append(facts,homeNode("h3","","Recent runs"));
      if(!task.runs?.length)view.append(homeNode("p","muted","No runs yet."));
      else{const runs=homeNode("ul","run-list");for(const [index,run] of task.runs.slice(0,5).entries()){const item=homeNode("li");item.append(homeNode("span","task-meta",`${homeTime(run.finishedAt)} · ${run.status}${run.model?` · ${run.model}`:""}`),homeNode("span","run-summary",run.summary||"No summary"));
        if(Array.isArray(run.cards)&&run.cards.length)appendCards(item,index===0?shownRunCards(run):run.cards,`run:${run.id}`);runs.append(item)}view.append(runs)}
      const prompt=homeNode("details","disclosure");prompt.append(homeNode("summary","","Instructions"),homeNode("p","run-summary",task.prompt));view.append(prompt);
      return view}
    function workspaceView(task){const workspace=task.workspace,query=$("tasksSearch").value.trim().toLowerCase(),searching=Boolean(query);
      if(!workspace.records.length)return homeNode("p","muted tasks-empty",`No ${homeNoun(workspace,2)} yet. Tell Cantrip Home about one in Chat.`);
      const records=searching?workspace.records.filter(record=>Object.values(record.values).some(value=>String(value).toLowerCase().includes(query))):workspace.records;
      setText($("tasksStatus"),searching?`${records.length} ${homeNoun(workspace,records.length)} found`:"");
      const view=homeNode("div","workspace-records"),sections=workspaceSections(workspace,records,searching);
      // Cards built from the records (bills due this week), and the latest run's cards, above the list.
      if(!searching){const cards=tasksState?.workspaceCards?.[task.id]||[],run=task.runs?.[0];
        if(cards.length){const box=homeNode("div","workspace-cards");appendCards(box,cards,`workspace:${task.id}`);view.append(box)}
        if(Array.isArray(run?.cards)&&run.cards.length){const box=homeNode("section","workspace-run");box.append(homeNode("span","task-meta",`Latest run · ${homeTime(run.finishedAt)}`),homeNode("span","run-summary",run.summary||""));appendCards(box,shownRunCards(run),`run:${run.id}`);view.append(box)}}
      if(searching&&!records.length)view.append(homeNode("p","muted tasks-empty",`No ${homeNoun(workspace,2)} match.`));
      if(!sections){if(records.length)view.append(recordList(task,records));return view}
      const remembered=loadWorkspaceGroups(task.id);
      for(const section of sections){const group=homeNode("details",`record-group${searching?" searching":""}`),summary=homeNode("summary");
        group.dataset.group=section.id;group.open=searching||!(remembered[section.id]??section.startsCollapsed);summary.dataset.focusKey=`group:${section.id}`;
        summary.append(homeNode("span","group-title",section.title),homeNode("span","group-count",String(section.records.length)),homeNode("span","sr-only",` ${homeNoun(workspace,section.records.length)}`));
        // Only the user's own toggles are remembered, never a search's temporary expansion.
        summary.addEventListener("click",event=>{if(searching){event.preventDefault();return}const saved=loadWorkspaceGroups(task.id);saved[section.id]=group.open;saveWorkspaceGroups(task.id,saved)});
        group.append(summary,section.records.length?recordList(task,section.records):homeNode("p","muted group-empty",`No ${homeNoun(workspace,2)}.`));view.append(group)}
      return view}
    function recordList(task,records){const workspace=task.workspace,list=homeNode("ul","record-list"),fields=new Map(workspace.fields.map(field=>[field.key,field])),layout=workspace.list;
      for(const record of records){const item=homeNode("li"),details=homeNode("details","record"),summary=homeNode("summary"),head=homeNode("span","record-head");
        details.open=tasksState?.openRecords.has(record.id)||false;details.addEventListener("toggle",()=>{if(details.open)tasksState?.openRecords.add(record.id);else tasksState?.openRecords.delete(record.id)});
        summary.dataset.focusKey=`record:${record.id}`;head.append(homeNode("span","record-title",record.values[layout.titleField]||workspace.recordLabel));
        const badge=layout.badgeField&&record.values[layout.badgeField];if(badge)head.append(homeNode("span",`record-badge ${badgeTone(badge)}`.trim(),badge));
        summary.append(head);
        const subtitles=layout.subtitleFields.flatMap(key=>{const field=fields.get(key),value=record.values[key];return field&&value?[`${field.label}: ${formatHomeValue(field,value)}`]:[]});
        if(subtitles.length)summary.append(homeNode("span","record-subtitle",subtitles.join(" · ")));
        const dateField=layout.dateField&&fields.get(layout.dateField),date=dateField&&record.values[dateField.key];
        if(date)summary.append(homeNode("span","record-date",`${dateField.label}: ${formatHomeValue(dateField,date)}`));
        const cards=recordCardsNode(task,record);details.append(summary,...(cards?[cards]:[]),recordDetails(workspace,record,fields));item.append(details);list.append(item)
        if(cards){if(details.open)loadRecordCards(task,record,cards);details.addEventListener("toggle",()=>{if(details.open)loadRecordCards(task,record,cards)})}}
      return list}
    // A record's weather and map cards: fetched while its detail is open, again every refreshAfter seconds.
    function hasRecordCards(workspace){return (workspace?.cards||[]).some(spec=>spec.kind==="weather"||spec.kind==="map")}
    function recordCardsNode(task,record){if(!hasRecordCards(task.workspace))return null;const box=homeNode("div","record-cards");box.dataset.record=record.id;
      const cached=tasksState?.recordCards.get(record.id);if(cached?.cards?.length)appendCards(box,cached.cards,`record:${record.id}`);return box}
    async function loadRecordCards(task,record,box){const state=tasksState;if(!state)return;const entry=state.recordCards.get(record.id);
      if(entry&&(entry.loading||Date.now()-entry.at<(entry.refreshAfter||300)*1000))return;
      state.recordCards.set(record.id,{cards:entry?.cards||[],at:entry?.at||0,refreshAfter:entry?.refreshAfter||300,loading:true});
      try{const data=await api(`/api/v1/home/tasks/${encodeURIComponent(task.id)}/records/${encodeURIComponent(record.id)}/cards`);if(state!==tasksState)return;
        const cards=Array.isArray(data.cards)?data.cards:[];state.recordCards.set(record.id,{cards,at:Date.now(),refreshAfter:Number(data.refreshAfter)||300,loading:false});
        const live=box.isConnected?box:document.querySelector(`#tasksBody .record-cards[data-record="${record.id}"]`);if(live){live.replaceChildren();appendCards(live,cards,`record:${record.id}`)}}
      catch{if(state===tasksState)state.recordCards.set(record.id,{cards:entry?.cards||[],at:Date.now(),refreshAfter:60,loading:false})}}
    function refreshOpenRecordCards(){const state=tasksState,task=state?.tasks.find(item=>item.id===state.taskID);if(!task?.workspace)return;
      for(const box of document.querySelectorAll("#tasksBody details.record[open] .record-cards")){const record=task.workspace.records.find(item=>item.id===box.dataset.record);if(record)loadRecordCards(task,record,box)}}
    function recordDetails(workspace,record,fields){const body=homeNode("div","record-details");
      const sections=workspace.detailSections.length?workspace.detailSections:[{title:null,fields:workspace.fields.map(field=>field.key)}];
      for(const section of sections){if(section.title)body.append(homeNode("h3","",section.title));const list=homeNode("dl");
        for(const key of section.fields){const field=fields.get(key);if(!field)continue;const value=record.values[key],cell=homeNode("dd");
          if(field.kind==="url"&&/^https?:[/][/]/i.test(value||"")){const link=homeNode("a","",value);link.href=value;link.target="_blank";link.rel="noopener noreferrer";cell.append(link)}
          else{cell.textContent=formatHomeValue(field,value);if(!value)cell.className="muted"}
          list.append(homeNode("dt","",field.label),cell)}
        body.append(list)}
      return body}
    // Background: Cantrip Home's scheduled-task and incident runs, each with its result and cards; Full Log shows
    // the runs' reports from Home's background log.
    let backgroundState=null;
    const backgroundStatus={running:"Running",succeeded:"Done",failed:"Failed",cancelled:"Stopped",interrupted:"Interrupted",skipped:"Skipped"};
    function openBackground(){closeBackground();backgroundState={token,runs:[],queued:[],sessionID:null,view:"list",loaded:false,loading:false,timer:setInterval(()=>loadBackground(),10000)};
      setText($("backgroundError"),"");renderBackground();$("backgroundPanel").showModal();$("backgroundTitle").focus();loadBackground()}
    function closeBackground(){if(backgroundState)clearInterval(backgroundState.timer);backgroundState=null}
    async function loadBackground(){const state=backgroundState;if(!state||state.loading)return;state.loading=true;
      try{const data=await api("/api/v1/home/background");if(state!==backgroundState)return;setText($("backgroundError"),"");
        const builds=data.builds&&(data.builds.running?.length||data.builds.waiting?.length)?data.builds:null,tabTasks=(Array.isArray(data.tabTasks)?data.tabTasks:[]).filter(tab=>Array.isArray(tab?.tasks)&&tab.tasks.length);
        const next=JSON.stringify([data.runs,data.queued,builds,tabTasks]);if(next!==state.last||builds||tabTasks.length){state.last=next;state.runs=data.runs||[];state.queued=data.queued||[];state.builds=builds;state.tabTasks=tabTasks;state.sessionID=data.sessionID||null;state.loaded=true;if(state.view==="list")renderBackground()}
        else if(!state.loaded){state.loaded=true;renderBackground()}}
      catch(error){if(state===backgroundState){setText($("backgroundError"),`Couldn't load background runs: ${error.message}`);if(!state.loaded){state.loaded=true;renderBackground()}}}
      finally{state.loading=false}}
    function renderBackground(){const state=backgroundState;if(!state)return;const body=$("backgroundBody"),panel=$("backgroundPanel"),scroll=panel.scrollTop;
      $("backgroundBack").classList.toggle("hidden",state.view!=="log");$("backgroundLog").classList.toggle("hidden",state.view==="log"||!state.sessionID);setText($("backgroundTitle"),state.view==="log"?"Background log":"Background");
      if(state.view==="log"){body.replaceChildren(state.logNode||homeNode("p","muted tasks-empty","Loading the log…"));return}
      const view=homeNode("div");
      if(!state.loaded){view.append(homeNode("p","muted tasks-empty","Loading background runs…"));body.replaceChildren(view);return}
      // Each tab's running background agents (watchers, parallel requests), stoppable here; the tab's name opens it.
      if(state.tabTasks?.length){view.append(homeNode("div","bg-head","In tabs"));
        for(const tab of state.tabTasks){const group=homeNode("div","bg-tab-tasks"),count=`${tab.tasks.length} ${tab.tasks.length===1?"task":"tasks"}`,head=homeNode("button","bg-tab-head");head.type="button";
          head.append(homeNode("strong","",tab.tabTitle||"A tab"),homeNode("span","muted",` · ${count}`),homeNode("span","bg-tab-open","Open ›"));head.setAttribute("aria-label",`${tab.tabTitle||"A tab"}, ${count}. Open tab`);
          head.onclick=()=>{if(!sessionItems.some(item=>item.id===tab.tabID)){setText($("backgroundError"),"That tab is no longer open.");return}$("backgroundPanel").close();selectTab(tab.tabID);renderedPayload="";refresh()};
          group.append(head);for(const agent of tab.tasks)group.append(subagentCard(tab.tabID,agent,`bg:${tab.tabID}`));view.append(group)}}
      if(state.builds){const builds=state.builds;view.append(homeNode("div","bg-head","Jobs"));const list=homeNode("ul","bg-list");
        const rows=[...(builds.running||[]).map((build)=>[build,0]),...(builds.waiting||[]).map((build,index)=>[build,index+1])];
        for(const [build,place] of rows){const item=homeNode("li","bg-run"),detail=buildQueueDetail(build,place),extra=buildQueueExtra(build),pipe=buildQueuePipeline(build);
          item.setAttribute("aria-label",[build.title,detail,pipe?buildQueuePipelineLabel(build.pipeline):"",extra].filter(Boolean).join(", "));
          item.append(homeNode("strong","task-title",build.title),homeNode("span","task-meta",detail));if(pipe)item.append(pipe);if(extra)item.append(homeNode("span","run-summary bg-job-log",extra));list.append(item)}
        view.append(list,homeNode("p","muted",buildQueueFootnote(builds)))}
      if(state.queued.length){view.append(homeNode("div","bg-head","Waiting"));const list=homeNode("ul","bg-list");
        for(const job of state.queued){const item=homeNode("li","bg-run");item.append(homeNode("strong","task-title",job.label),homeNode("span","task-meta",job.reason||"Queued"));list.append(item)}view.append(list)}
      view.append(homeNode("div","bg-head","Scheduled and automated"));
      if(!state.runs.length)view.append(homeNode("p","muted tasks-empty","No background runs yet."));
      else{const list=homeNode("ul","bg-list");
        for(const run of state.runs){const item=homeNode("li","bg-run");item.setAttribute("aria-label",`${run.label}, ${backgroundStatus[run.status]||run.status}`);
          const when=run.finishedAt??run.startedAt;item.append(homeNode("strong","task-title",run.label),homeNode("span","task-meta",[run.kind==="incident"?"Incident":"Scheduled task",backgroundStatus[run.status]||run.status,when!=null?homeTime(when):"",run.model||""].filter(Boolean).join(" · ")));
          const result=run.status==="running"?(run.activity||"Running…"):(run.summary||"");if(result)item.append(homeNode("span","run-summary",result));
          if(run.status!=="running"&&Array.isArray(run.cards)&&run.cards.length)appendCards(item,run.cards,`bg:${run.id}`);list.append(item)}
        view.append(list)}
      body.replaceChildren(view);panel.scrollTop=scroll}
    // The Mac's build queue (CantripBuildQueueFormat on iOS): where a build comes from, its place in line and time.
    // Other long jobs (kind "job") come from MachineJobs: state, project, current step and their log's last line.
    function buildQueueOrigin(build){const tab=(build.tabTitle||"").trim();
      if(build.source==="ci")return build.job?`CI · ${build.job}`:"CI job";if(build.source==="background")return "Home background run";
      if(build.source==="child")return tab?`Child tab · ${tab}`:"Child tab";if(build.source==="other")return "Started outside Cantrip";return tab||"A tab"}
    const buildQueueStates={waitingOnDisk:"Waiting on disk",idle:"Idle",paused:"Paused"};
    function buildQueueExtra(build){return [build.step?`Now: ${build.step}`:"",build.logLine?`${build.logFile||"Log"}: ${build.logLine}`:""].filter(Boolean).join("\\n")}
    function buildQueueStepName(pipeline,step){return String(pipeline.steps[step-1]||"").trim()||`Step ${step}`}
    function buildQueuePercent(fraction){return typeof fraction==="number"?`${Math.floor(Math.min(Math.max(fraction,0),1)*100)}%`:""}
    function buildQueuePipelineLabel(pipeline){const total=pipeline.steps.length,current=Math.min(Math.max(pipeline.current|0,1),total),percent=buildQueuePercent(pipeline.fraction),range=(from,to)=>Array.from({length:Math.max(0,to-from+1)},(_,i)=>buildQueueStepName(pipeline,from+i));
      return [`Step ${current} of ${total}: ${buildQueueStepName(pipeline,current)}${percent?`, ${percent}`:""}.`,current>1?`Done: ${range(1,current-1).join(", ")}.`:"",current<total?`Next: ${range(current+1,total).join(", ")}.`:""].filter(Boolean).join(" ")}
    function buildQueuePipeline(build){const pipeline=build.pipeline;if(!pipeline||!Array.isArray(pipeline.steps)||!pipeline.steps.length)return null;
      const total=pipeline.steps.length,current=Math.min(Math.max(pipeline.current|0,1),total),known=typeof pipeline.fraction==="number",percent=buildQueuePercent(pipeline.fraction);
      const wrap=homeNode("div","bg-pipe"+(["paused","waitingOnDisk","idle"].includes(build.state)?" stalled":"")),bar=homeNode("div","bg-pipe-bar"),names=homeNode("div","bg-pipe-names");
      for(let step=1;step<=total;step++){const kind=step<current?"done":step===current?"now":"todo",segment=homeNode("span",kind);segment.title=`${step}. ${buildQueueStepName(pipeline,step)}`;
        if(step===current&&(known||build.state!=="paused")){const fill=homeNode("span",known?"fill":"fill sweep");if(known)fill.style.width=`${Math.min(Math.max(pipeline.fraction,0),1)*100}%`;segment.append(fill)}
        bar.append(segment);names.append(homeNode("span",kind,`${buildQueueStepName(pipeline,step)}${kind==="now"&&percent?` ${percent}`:""}`))}
      wrap.setAttribute("role","img");wrap.setAttribute("aria-label",buildQueuePipelineLabel(pipeline));wrap.append(bar,names);return wrap}
    function buildQueueOrdinal(n){const suffix=[11,12,13].includes(n%100)?"th":({1:"st",2:"nd",3:"rd"})[n%10]||"th";return `${n}${suffix}`}
    function buildQueueDetail(build,place){const elapsed=subagentElapsed({startedAt:build.since});
      if(place&&build.state!=="paused")return `Waiting · ${place===1?"Next":`${buildQueueOrdinal(place)} in line`} · ${buildQueueOrigin(build)} · ${elapsed}`;
      return [buildQueueStates[build.state]||"",buildQueueOrigin(build),build.project||"",elapsed].filter(Boolean).join(" · ")}
    function buildQueueFootnote(builds){const order="Your tabs go first, then child tabs and CI, then Home's background runs.";
      if(!builds.enabled)return "Long jobs running on your Mac. The build queue is off, so builds don't take turns.";
      if(builds.limit<builds.slots)return `1 build at a time while ${builds.reason||"the Mac is busy"} (normally ${builds.slots}). ${order}`;
      return `Up to ${builds.slots===1?"1 build":`${builds.slots} builds`} at once on your Mac. ${order}`}
    async function openBackgroundLog(){const state=backgroundState;if(!state?.sessionID)return;state.view="log";state.logNode=null;renderBackground();
      try{const data=await api(`/api/v1/sessions/${encodeURIComponent(state.sessionID)}?history=recent`);if(state!==backgroundState||state.view!=="log")return;
        const session=data.session||{},log=homeNode("div","bg-log"),messages=(session.messages||[]).slice(-24);
        if(!messages.length)log.append(homeNode("p","muted tasks-empty","The log is empty."));
        for(const message of messages){if(message.role!=="user"&&message.role!=="assistant")continue;const row=homeNode("article",`message ${message.role}`);row.dataset.messageId=message.id;
          if(message.role==="user"){const raw=message.displayText||message.text||"",autoNotice=parseAutomatedNotice(raw,message.automatedNotice);row.append(autoNotice?automatedNoticeElement(autoNotice,`bg:${message.id}`,activityClock(message.createdAt)):homeNode("p","task-meta",raw.split("\\n")[0]));if(message.privacy)row.append(privacyBadge(message.privacy))}
          else appendReply(row,message,[],{id:state.sessionID,isLocalPrivate:false});log.append(row)}
        state.logNode=log;renderBackground();$("backgroundPanel").scrollTop=$("backgroundPanel").scrollHeight}
      catch(error){if(state===backgroundState)setText($("backgroundError"),`Couldn't load the log: ${error.message}`)}}
    // Artifacts: files Cantrip Home saved on the Mac. Images open in the viewer; other files download.
    // Downloads stream the original file (or a folder's zip) from the Mac; nothing gets a public address.
    let artifactsState=null,artifactThumbActive=0;const artifactThumbs=new Map(),artifactThumbQueue=[];
    function openArtifacts(){closeArtifacts();artifactsState={token,artifacts:[],revision:null,loaded:false,failed:false,loading:false,opening:null,timer:setInterval(()=>loadArtifacts(),15000)};
      setText($("artifactsError"),"");renderArtifacts();$("artifactsPanel").showModal();$("artifactsTitle").focus();loadArtifacts()}
    function closeArtifacts(){if(artifactsState)clearInterval(artifactsState.timer);artifactsState=null}
    async function loadArtifacts(){const state=artifactsState;if(!state||state.loading)return;state.loading=true;
      try{const data=await api("/api/v1/home/artifacts"+(state.loaded&&state.revision?`?revision=${encodeURIComponent(state.revision)}`:""));if(state!==artifactsState)return;state.failed=false;setText($("artifactsError"),"");
        if(data.unchanged)return;
        if(!state.loaded||data.revision!==state.revision){state.revision=data.revision;state.artifacts=data.artifacts||[];state.supportsDownloads=data.supportsDownloads===true;state.loaded=true;renderArtifacts()}}
      catch(error){if(state===artifactsState){setText($("artifactsError"),`Couldn't load artifacts: ${error.message}`);if(!state.loaded){state.loaded=true;state.failed=true;renderArtifacts()}}}
      finally{state.loading=false}}
    function renderArtifacts(){const state=artifactsState;if(!state)return;const panel=$("artifactsPanel"),body=$("artifactsBody"),scroll=panel.scrollTop,focused=document.activeElement?.closest?.("#artifactsBody [data-focus-key]")?.dataset.focusKey;
      if(!state.loaded)body.replaceChildren(homeNode("p","muted tasks-empty","Loading artifacts…"));
      else if(!state.artifacts.length)body.replaceChildren(homeNode("p","muted tasks-empty",state.failed?"Artifacts are unavailable right now.":"No artifacts yet. Documents and media created in Cantrip Home are collected here automatically."));
      else{const list=homeNode("ul","artifact-grid");for(const artifact of state.artifacts)list.append(artifactItem(artifact));body.replaceChildren(list)}
      panel.scrollTop=scroll;if(focused)Array.from(body.querySelectorAll("[data-focus-key]")).find(node=>node.dataset.focusKey===focused)?.focus()}
    function artifactKind(artifact){const kind=String(artifact.kind||"file");return kind[0].toUpperCase()+kind.slice(1)}
    function artifactSize(bytes){if(!(bytes>=0))return"";const units=["bytes","KB","MB","GB"];let value=bytes,unit=0;while(value>=1000&&unit<units.length-1){value/=1000;unit++}
      return unit?`${value<10?value.toFixed(1):Math.round(value)} ${units[unit]}`:`${bytes} ${bytes===1?"byte":"bytes"}`}
    function artifactDuration(seconds){const total=Math.round(seconds),minutes=Math.floor(total/60),rest=total%60;return`${minutes}:${String(rest).padStart(2,"0")}`}
    function artifactFileName(artifact){return String(artifact.relativePath||"").split("/").pop()||artifact.title}
    function artifactFolder(artifact){const parts=String(artifact.relativePath||"").split("/").filter(Boolean);return parts.length>1?parts[0]:null}
    function artifactBadge(artifact){const extension=artifactFileName(artifact).split(".");return extension.length>1?extension.pop().slice(0,5).toUpperCase():artifactKind(artifact)}
    function artifactAction(kind,artifact,label,icon,action){const button=homeNode("button","artifact-action");button.type="button";button.title=label;button.setAttribute("aria-label",label);
      button.dataset.focusKey=`artifact-${kind}:${artifact.id}`;button.innerHTML=`<svg viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" d="${icon}"/></svg>`;button.onclick=()=>action(button);return button}
    function artifactItem(artifact){const item=homeNode("li"),card=homeNode("button","artifact-card"),thumb=homeNode("span","artifact-thumb"),meta=homeNode("span","artifact-meta"),actions=homeNode("span","artifact-actions"),folder=artifactFolder(artifact);
      card.type="button";card.dataset.focusKey=`artifact:${artifact.id}`;card.title=artifact.kind==="image"?"Opens the image":"Downloads the file";card.onclick=()=>openArtifact(artifact,card);
      meta.append(homeNode("span","artifact-kind",artifactKind(artifact)),homeNode("span",null,artifactSize(artifact.size)));card.append(thumb,homeNode("span","artifact-title",artifact.title),meta);
      actions.append(artifactAction("download",artifact,`Download ${artifact.title}`,"M11 3h2v9.2l3.3-3.3 1.4 1.4L12 16l-5.7-5.7 1.4-1.4 3.3 3.3zM5 18h14v2H5z",button=>downloadArtifact(artifact,null,button)));
      if(folder&&artifactsState?.supportsDownloads)actions.append(artifactAction("folder",artifact,`Download the ${folder} folder as a zip`,"M3 5h7l2 2h9v12H3zm8 4v4.2l-1.6-1.6-1.4 1.4 4 4 4-4-1.4-1.4-1.6 1.6V9z",button=>downloadArtifact(artifact,folder,button)));
      actions.append(artifactAction("delete",artifact,`Delete ${artifact.title}`,"M9 3h6l1 2h4v2H4V5h4zM6 9h12l-1 12H7zm4 2v8h1.5v-8zm2.5 0v8H14v-8z",()=>deleteArtifact(artifact)));
      item.append(card,actions);showArtifactThumb(artifact,card);return item}
    function showArtifactThumb(artifact,card){const cached=artifactThumbs.get(artifact.id),thumb=card.querySelector(".artifact-thumb"),kind=card.querySelector(".artifact-kind");
      if(cached?.src){const img=homeNode("img");img.alt="";img.src=cached.src;thumb.replaceChildren(img)}else thumb.replaceChildren(homeNode("span",null,artifactBadge(artifact)));
      if(cached?.duration)setText(kind,`${artifactKind(artifact)} · ${artifactDuration(cached.duration)}`);
      card.setAttribute("aria-label",[artifact.title,artifactKind(artifact),cached?.duration?artifactDuration(cached.duration):null,artifactSize(artifact.size)].filter(Boolean).join(", "));
      if(!cached&&(artifact.kind==="image"||artifact.kind==="video")){artifactThumbs.set(artifact.id,{pending:true});artifactThumbQueue.push(artifact);pumpArtifactThumbs()}}
    function pumpArtifactThumbs(){while(artifactThumbActive<3&&artifactThumbQueue.length){const artifact=artifactThumbQueue.shift(),requestToken=token;artifactThumbActive++;
      api(`/api/v1/home/artifacts/${artifact.id}/thumbnail`).then(data=>{if(requestToken===token)artifactThumbs.set(artifact.id,{src:`data:image/jpeg;base64,${data.data}`,duration:data.durationSeconds})},
        ()=>{if(requestToken===token)artifactThumbs.set(artifact.id,{failed:true})})
      .finally(()=>{artifactThumbActive--;const card=document.querySelector(`#artifactsBody [data-focus-key="artifact:${artifact.id}"]`);if(card)showArtifactThumb(artifact,card);pumpArtifactThumbs()})}}
    async function openArtifact(artifact,card){const state=artifactsState;if(!state||state.opening)return;
      if(artifact.kind==="image"){openImageViewer({kind:"preview",label:artifact.title,img:card.querySelector(".artifact-thumb img"),
        load:async()=>{const data=await mcpFetch(`/api/v1/home/artifacts/${artifact.id}`);return`data:${data.artifact?.mimeType||"image/png"};base64,${data.data}`}});return}
      downloadArtifact(artifact,null,card)}
    // Paired fetch of the original bytes (or the folder's zip), then a normal browser download.
    async function downloadArtifact(artifact,folder,control){const state=artifactsState;if(!state||state.opening)return;const label=folder?`the ${folder} folder`:artifact.title;
      state.opening=artifact.id;control?.setAttribute("aria-busy","true");setText($("artifactsError"),"");setText($("artifactsStatus"),`Downloading ${label}…`);
      try{let blob;
        if(state.supportsDownloads){const response=await cluster.request(`/api/v1/home/artifacts/${artifact.id}/${folder?"folder":"file"}`,{headers:{Authorization:`Bearer ${token}`}});
          if(!response.ok){const data=await response.json().catch(()=>({}));throw Error(data.error||`HTTP ${response.status}`)}
          blob=await response.blob()}
        else{const data=await mcpFetch(`/api/v1/home/artifacts/${artifact.id}`),binary=atob(data.data),bytes=new Uint8Array(binary.length);for(let index=0;index<binary.length;index++)bytes[index]=binary.charCodeAt(index);
          blob=new Blob([bytes],{type:data.artifact?.mimeType||"application/octet-stream"})}
        const url=URL.createObjectURL(blob),link=homeNode("a");link.href=url;link.download=folder?`${folder}.zip`:artifactFileName(artifact);document.body.append(link);link.click();link.remove();
        setTimeout(()=>URL.revokeObjectURL(url),60000);setText($("artifactsStatus"),`Downloaded ${label}.`)}
      catch(error){setText($("artifactsError"),`Couldn't download ${label}: ${error.message}`)}
      finally{if(state===artifactsState)state.opening=null;control?.removeAttribute("aria-busy")}}
    async function deleteArtifact(artifact){if(!confirm(`Delete ${artifact.title}?\n\nThis permanently deletes the file from your Mac.`))return;
      try{await api(`/api/v1/home/artifacts/${artifact.id}`,{method:"DELETE"});artifactThumbs.delete(artifact.id);const state=artifactsState;if(!state)return;
        state.artifacts=state.artifacts.filter(item=>item.id!==artifact.id);renderArtifacts();setText($("artifactsStatus"),`Deleted ${artifact.title}.`);$("artifactsTitle").focus();loadArtifacts()}
      catch(error){setText($("artifactsError"),`Couldn't delete ${artifact.title}: ${error.message}`)}}
    function createArtifactInChat(){const home=sessionItems.find(item=>item.isCantripHome);$("artifactsPanel").close();
      if(home&&selected!==home.id){selectTab(home.id);renderedPayload="";renderProgress(home);refresh()}
      const draft=$("draft");if(!draft.value.trim())draft.value="Create a ";draft.dispatchEvent(new Event("input",{bubbles:true}));draft.focus();draft.setSelectionRange(draft.value.length,draft.value.length)}
    $("homeArtifacts").onclick=openArtifacts;$("artifactsDone").onclick=()=>$("artifactsPanel").close();$("artifactsCreate").onclick=createArtifactInChat;
    $("artifactsPanel").addEventListener("close",()=>{closeArtifacts();$("artifactsBody").replaceChildren();setText($("artifactsStatus"),"")});
    $("homeBackground").onclick=openBackground;$("backgroundDone").onclick=()=>$("backgroundPanel").close();$("backgroundLog").onclick=openBackgroundLog;
    $("backgroundBack").onclick=()=>{if(!backgroundState)return;backgroundState.view="list";renderBackground()};$("backgroundPanel").addEventListener("close",()=>{closeBackground();$("backgroundBody").replaceChildren()});
    $("homeTasks").onclick=openTasks;$("tasksDone").onclick=()=>$("tasksPanel").close();$("tasksBack").onclick=()=>{if(tasksState?.viewID)showView(null);else showTask(null)};
    $("tasksSearch").oninput=()=>{if(tasksState){renderTasks();$("tasksPanel").scrollTop=0}};
    $("tasksPanel").addEventListener("close",()=>{closeTasks();$("tasksBody").replaceChildren();setText($("tasksStatus"),"")});
    function readTabLink(){const match=/^#tab=([0-9A-Fa-f-]{36})$/.exec(location.hash);return match?match[1].toUpperCase():null}
    let tabLink=readTabLink();window.addEventListener("hashchange",()=>{tabLink=readTabLink();if(tabLink&&token)refresh()});
    // Private artwork: one decoded pack in memory, never in history, storage, URLs or logs.
    const personalMascotKey="cantrip.mascot.personal.enabled",personalCelebrationDuration=1.2;
    function readPersonalMascotEnabled(){try{return localStorage.getItem(personalMascotKey)!=="false"}catch{return true}}
    let personalEnabled=readPersonalMascotEnabled(),personalHome=null,personalConnectionEpoch=0;
    let personalState={revision:null,pack:null,error:null,hostError:null,attempts:0,retryAt:0,loading:false,controller:null,token};
    let personalFrame=0,personalLastFrame=0,personalOnScreen=true,personalMood="idle",personalHop=null;
    const personalMotion=matchMedia("(prefers-reduced-motion: reduce)"),personalDark=matchMedia("(prefers-color-scheme: dark)");
    function clearPersonalPack(revision=null,hostError=null){
      personalState.controller?.abort();personalState.pack?.dispose();
      personalState={revision,pack:null,error:hostError,hostError,attempts:0,retryAt:0,loading:false,controller:null,token};
      personalHop=null;const canvas=$("personalMascotCanvas");canvas.getContext("2d")?.clearRect(0,0,canvas.width,canvas.height);
      if(personalFrame)cancelAnimationFrame(personalFrame);personalFrame=0}
    function resetPersonalMascot(){personalConnectionEpoch++;clearPersonalPack();personalHome=null;renderPersonalMascot()}
    function personalRevision(value){return typeof value==="string"&&/^[a-f0-9]{64}$/.test(value)?value:null}
    function personalPNG(value){
      if(typeof value!=="string"||!value.length||value.length>2666668||value.length%4||!/^[A-Za-z0-9+/]*={0,2}$/.test(value))throw Error("Invalid personal mascot PNG.");
      const bytes=Uint8Array.from(atob(value),char=>char.charCodeAt(0));
      if(bytes.length<33||bytes.length>2000000||[137,80,78,71,13,10,26,10].some((byte,index)=>bytes[index]!==byte))throw Error("Invalid personal mascot PNG.");
      const header=new DataView(bytes.buffer),size=header.getUint32(16);
      if(header.getUint32(8)!==13||header.getUint32(12)!==0x49484452||size<1||size>1024||size!==header.getUint32(20))throw Error("Personal mascot images must be square, up to 1024 pixels.");
      return {bytes,size}}
    async function decodePersonalMascot(data,revision){
      if(!data||data.version!==1||personalRevision(data.revision)!==revision||![data.sparkX,data.sparkY].every(point=>typeof point==="number"&&Number.isFinite(point)&&point>=0&&point<=1))throw Error("Invalid personal mascot pack or revision.");
      const portrait=personalPNG(data.portrait),blink=personalPNG(data.blink),decoded=[];
      if(portrait.size!==blink.size)throw Error("Personal mascot images must have matching sizes.");
      try{for(const image of [portrait,blink]){const bitmap=await createImageBitmap(new Blob([image.bytes],{type:"image/png"}));decoded.push(bitmap);
          if(bitmap.width!==image.size||bitmap.height!==image.size)throw Error("Invalid image size.")}
        return {portrait:decoded[0],blink:decoded[1],sparkX:data.sparkX,sparkY:data.sparkY,dispose:()=>decoded.forEach(image=>image.close())}}
      catch{decoded.forEach(image=>image.close());throw Error("Could not decode personal mascot PNGs.")}}
    let hostMascotProfile=null,hostMascotCatalog=null,hostMascotCatalogRev=null,hostMascotActivePack=null,hostMascotLoading=false;
    function observePersonalMascot(listed){
      personalHome=listed.home||null;const revision=personalRevision(listed.privateMascotRevision),error=typeof listed.privateMascotError==="string"&&listed.privateMascotError?`Personal mascot: ${listed.privateMascotError}`:null;
      if(personalState.revision!==revision||personalState.hostError!==error||personalState.token!==token)clearPersonalPack(revision,error);
      if(listed.mascotProfile&&typeof listed.mascotProfile.name==="string"){hostMascotProfile=listed.mascotProfile;try{localStorage.setItem("cantrip.mascot.name",hostMascotProfile.name==="Pip"?"":hostMascotProfile.name)}catch{}}
      const nextCatRev=typeof listed.mascotCatalogRevision==="string"?listed.mascotCatalogRevision:null;
      if(nextCatRev&&nextCatRev!==hostMascotCatalogRev){hostMascotCatalogRev=nextCatRev;loadHostMascotCatalog()}
      renderPersonalMascot();loadPersonalMascot()}
    async function loadHostMascotCatalog(){
      if(!token||hostMascotLoading)return;hostMascotLoading=true;
      try{const cat=await api("/api/v1/mascots",{cache:"no-store",wait:true});hostMascotCatalog=cat;hostMascotProfile=cat.profile||hostMascotProfile;
        const activeID=hostMascotProfile?.activeMascotID;const summary=(cat.packs||[]).find(p=>p.id===activeID)||null;
        if(summary&&summary.kind==="sprite"&&summary.id!=="personal"){
          const full=await api(`/api/v1/mascots/${encodeURIComponent(summary.id)}?revision=${encodeURIComponent(summary.revision)}`,{cache:"no-store",wait:true});
          const rawFrames=full?.frames||{},bitmaps={};
          for(const [st,b64] of Object.entries(rawFrames)){if(typeof b64!=="string")continue;try{const bin=atob(b64);const bytes=new Uint8Array(bin.length);for(let i=0;i<bin.length;i++)bytes[i]=bin.charCodeAt(i);bitmaps[st]=await createImageBitmap(new Blob([bytes],{type:"image/png"}))}catch{}}
          hostMascotActivePack={...summary,bitmap:bitmaps.idle||null,bitmaps}}
        else{hostMascotActivePack=summary}
        syncHostMascotControls();renderPersonalMascot()}
      catch{}finally{hostMascotLoading=false}}
    function syncHostMascotControls(){
      const nameEl=$("hostMascotName"),sel=$("hostMascotSelect"),ren=$("hostMascotRenameBtn"),gen=$("hostMascotGenerateBtn"),imp=$("hostMascotImportBtn");
      if(nameEl)nameEl.textContent=hostMascotProfile?.name||"Cantrip Home";
      if(sel&&hostMascotCatalog?.packs?.length){
        sel.replaceChildren(...hostMascotCatalog.packs.map(p=>{const o=document.createElement("option");o.value=p.id;o.textContent=p.title;o.selected=p.id===hostMascotProfile?.activeMascotID;return o}));
        sel.style.display="";if(ren)ren.style.display="";if(gen)gen.style.display="";if(imp)imp.style.display=""}}
    function paintVectorMascot(ctx,pack,pose,pixels,showBg=true){
      const pal=pack?.palette||{bgTop:"#192842",bgBottom:"#000000",primary:"#F5F1FF",secondary:"#7C63E6",accent:"#5CE8DC",eye:"#5CE8DC",cheek:"#FF7EB3",ink:"#181233"};
      ctx.save();ctx.scale(pixels,pixels);
      if(showBg){ctx.beginPath();ctx.arc(.5,.5,.5,0,Math.PI*2);
        const bg=ctx.createLinearGradient(0,0,0,1);bg.addColorStop(0,pal.bgTop);bg.addColorStop(1,pal.bgBottom);ctx.fillStyle=bg;ctx.fill();ctx.clip()}
      ctx.translate(.5,.54+pose.hop);ctx.rotate(pose.tilt);const fit=showBg?1:0.9;ctx.scale(pose.scale*fit,pose.scale*fit);
      // Ears
      const earStyle=pack?.vectorSpec?.earStyle||"tallFox";
      if(earStyle==="tallFox"||earStyle==="cat"){
        for(const s of [-1,1]){ctx.beginPath();ctx.moveTo(s*.32,-.06);ctx.quadraticCurveTo(s*.40,-.40,s*.28,-.44);ctx.quadraticCurveTo(s*.14,-.36,s*.08,-.14);ctx.closePath();ctx.fillStyle=pal.primary;ctx.fill();
          ctx.beginPath();ctx.moveTo(s*.28,-.10);ctx.quadraticCurveTo(s*.33,-.33,s*.26,-.36);ctx.quadraticCurveTo(s*.16,-.30,s*.12,-.14);ctx.closePath();ctx.fillStyle=pal.accent;ctx.fill()}}
      // Head
      ctx.beginPath();ctx.ellipse(0,.02,.34,.28,0,0,Math.PI*2);ctx.fillStyle=pal.primary;ctx.fill();
      // Forehead diamond rune
      ctx.beginPath();ctx.moveTo(0,-.18);ctx.lineTo(.035,-.12);ctx.lineTo(0,-.07);ctx.lineTo(-.035,-.12);ctx.closePath();ctx.fillStyle=pal.accent;ctx.fill();
      // Eyes
      for(const sx of [-.14,.14]){
        if(pose.closed){ctx.beginPath();ctx.moveTo(sx-.06,.02);ctx.quadraticCurveTo(sx,-.04,sx+.06,.02);ctx.strokeStyle=pal.ink;ctx.lineWidth=.035;ctx.lineCap="round";ctx.stroke()}
        else{ctx.beginPath();ctx.ellipse(sx,.02,.075,.085,0,0,Math.PI*2);ctx.fillStyle=pal.ink;ctx.fill();
          ctx.beginPath();ctx.ellipse(sx,.025,.05,.06,0,0,Math.PI*2);ctx.fillStyle=pal.eye;ctx.fill();
          ctx.beginPath();ctx.arc(sx,.02,.026,0,Math.PI*2);ctx.fillStyle=pal.ink;ctx.fill();
          ctx.beginPath();ctx.arc(sx+.02,-.01,.018,0,Math.PI*2);ctx.fillStyle="#fff";ctx.fill()}}
      // Tail wave
      ctx.beginPath();ctx.moveTo(-.32,.34);ctx.quadraticCurveTo(0,.22,.32,.34);ctx.strokeStyle=pal.accent;ctx.lineWidth=.06;ctx.lineCap="round";ctx.stroke();
      if(pose.spark){for(const [sx,sy] of [[-.36,-.20],[.36,-.18]]){ctx.beginPath();for(let i=0;i<8;i++){const a=i*Math.PI/4,r=i%2?.02:.055,x=sx+Math.cos(a)*r,y=sy+Math.sin(a)*r;if(i)ctx.lineTo(x,y);else ctx.moveTo(x,y)}ctx.closePath();ctx.fillStyle=pal.accent;ctx.fill()}}
      ctx.restore()}
    function paintThinkingMascot(canvas){
      const ctx=canvas?.getContext?.("2d");if(!ctx)return;
      const pixels=Math.max(18,Math.round(18*(devicePixelRatio||1)));
      if(canvas.width!==pixels||canvas.height!==pixels){canvas.width=pixels;canvas.height=pixels}
      ctx.setTransform(1,0,0,1,0,0);ctx.clearRect(0,0,pixels,pixels);
      const isLocal=canvas.dataset.localPrivate==="true",pack=personalState.pack;
      const hostCustom=!isLocal&&hostMascotActivePack&&!hostMascotActivePack.builtIn&&hostMascotActivePack.id!=="personal"?hostMascotActivePack:null;
      const hostHasCustom=Boolean(hostMascotActivePack&&!hostMascotActivePack.builtIn&&hostMascotActivePack.id!=="personal");
      const usePersonal=Boolean(pack&&(personalEnabled||(isLocal&&hostHasCustom))&&(isLocal||hostMascotProfile?.activeMascotID==="personal"||!hostMascotActivePack));
      const pose={closed:false,scale:1,tilt:0,hop:0,spark:0.9};
      if(hostCustom?.bitmap){const img=hostCustom.bitmaps?.thinking||hostCustom.bitmap;ctx.save();ctx.scale(pixels,pixels);
        const ar=img.width&&img.height?img.width/img.height:1;const dw=(ar>=1?1:ar)*0.94,dh=(ar>=1?1/ar:1)*0.94;
        ctx.drawImage(img,(1-dw)/2,(1-dh)/2,dw,dh);ctx.restore();return}
      if(hostCustom){paintVectorMascot(ctx,hostCustom,pose,pixels,false);return}
      if(usePersonal){ctx.save();ctx.scale(pixels,pixels);ctx.drawImage(pack.portrait,.03,.03,.94,.94);
        ctx.translate(pack.sparkX,pack.sparkY);ctx.beginPath();for(let i=0;i<8;i++){const a=i*Math.PI/4,r=i%2?.02:.075,x=Math.sin(a)*r,y=-Math.cos(a)*r;if(i)ctx.lineTo(x,y);else ctx.moveTo(x,y)}
        ctx.closePath();ctx.fillStyle="#ffd777";ctx.fill();ctx.restore();return}
      paintVectorMascot(ctx,isLocal?null:hostMascotActivePack,pose,pixels,false)}
    function repaintThinkingMascots(){if(typeof mascotThinkingReady==="undefined"||!mascotThinkingReady||typeof document.querySelectorAll!=="function")return;for(const c of document.querySelectorAll("canvas.mascot-thinking-indicator"))paintThinkingMascot(c)}
    async function loadPersonalMascot(){
      const state=personalState;
      if(!personalEnabled||!token||!state.revision||state.hostError||state.pack||state.loading||state.attempts>=3||Date.now()<state.retryAt)return;
      state.loading=true;state.attempts++;state.controller=new AbortController();
      try{const data=await api(`/api/v1/mascot?revision=${state.revision}`,{cache:"no-store",signal:state.controller.signal,wait:true});
        if(state!==personalState||state.token!==token)return;
        const pack=await decodePersonalMascot(data,state.revision);
        if(state!==personalState||state.token!==token){pack.dispose();return}state.pack=pack;state.error=null}
      catch(error){if(state!==personalState||state.token!==token)return;
        if(error.status===404||error.status===409)state.attempts=3;
        state.retryAt=Date.now()+(state.attempts===1?2000:8000);state.error=`Personal mascot unavailable: ${error.message||"Could not load the pack."}`}
      finally{if(state===personalState){state.loading=false;state.controller=null;renderPersonalMascot()}}}
    function personalBusy(mood){return ["thinking","searching","working","writing"].includes(mood)}
    function resolvePersonalMood(){
      if(document.documentElement.dataset.cantripConnected!=="true")return "sleeping";
      if(personalHome?.pendingInputCount)return "curious";
      const messages=personalHome?.messages||[],reply=messages.findLast(message=>message.role!=="handoff"&&!message.childResult);
      if(personalHome?.isStreaming){
        if(reply?.role==="assistant"){const tool=reply.activities?.findLast(activity=>activity.state==="running");
          if(tool){const name=String(tool.toolName||tool.title||"").toLowerCase();return ["view","read","grep","glob","rg","ls","find","fetch"].includes(name)||["search","fetch","get_","list_","lookup","browse"].some(part=>name.includes(part))?"searching":"working"}
          if(!String(personalHome.status||"").trim()&&reply.text)return "writing";
          if(reply.subagents?.some(agent=>!["completed","failed","cancelled"].includes(agent.status)))return "working"}
        return "thinking"}
      return reply?.role==="error"?"concerned":"idle"}
    function personalPose(mood,time,reduced,celebration){
      return {closed:mood==="sleeping"||(!reduced&&((time%4.8)+4.8)%4.8>=4.65),
        scale:reduced?1:1+.012*Math.sin(time*Math.PI*2/3.2),
        tilt:reduced?0:(mood==="thinking"?4:1.5)*Math.PI/180*Math.sin(time*Math.PI*2/(mood==="thinking"?2.6:7)),
        hop:reduced||celebration===null||celebration>=personalCelebrationDuration?0:-.065*Math.sin(Math.PI*Math.max(0,celebration)/personalCelebrationDuration),
        spark:personalBusy(mood)||mood==="listening"||mood==="speaking"?(reduced?0.8:.7+.3*Math.sin(time*Math.PI*2/1.2)):0}}
    function paintPersonalMascot(){
      const pack=personalState.pack,canvas=$("personalMascotCanvas"),ctx=canvas.getContext("2d");if(!ctx)return;
      const usePersonal=personalEnabled&&pack&&hostMascotProfile?.activeMascotID==="personal";
      const fallbackPersonal=personalEnabled&&pack&&!hostMascotActivePack;
      const pixels=Math.max(1,Math.round(40*(devicePixelRatio||1)));if(canvas.width!==pixels||canvas.height!==pixels){canvas.width=pixels;canvas.height=pixels}
      const elapsed=personalHop===null?null:(performance.now()-personalHop)/1000;if(elapsed>=personalCelebrationDuration)personalHop=null;
      const pose=personalPose(personalMood,personalMotion.matches?1:Date.now()/1000,personalMotion.matches,elapsed);
      ctx.setTransform(1,0,0,1,0,0);ctx.clearRect(0,0,pixels,pixels);
      if(usePersonal||fallbackPersonal){
        ctx.save();ctx.scale(pixels,pixels);
        ctx.beginPath();ctx.arc(.5,.5,.5,0,Math.PI*2);ctx.fillStyle=personalDark.matches?"#30213f":"#fff4df";ctx.fill();ctx.clip();
        ctx.translate(.5,.5+pose.hop);ctx.rotate(pose.tilt);ctx.scale(pose.scale,pose.scale);ctx.drawImage(pose.closed?pack.blink:pack.portrait,-.5,-.5,1,1);
        if(pose.spark){ctx.translate(pack.sparkX-.5,pack.sparkY-.5);ctx.scale(pose.spark,pose.spark);ctx.beginPath();
          for(let index=0;index<8;index++){const angle=index*Math.PI/4,radius=index%2?.015:.06,x=Math.sin(angle)*radius,y=-Math.cos(angle)*radius;if(index)ctx.lineTo(x,y);else ctx.moveTo(x,y)}
          ctx.closePath();ctx.fillStyle="#ffd777";ctx.fill()}ctx.restore();return}
      if(hostMascotActivePack?.bitmap){
        const pal=hostMascotActivePack.palette||{bgTop:"#192842",bgBottom:"#000000"};
        const bms=hostMascotActivePack.bitmaps||{};
        const img=(pose.closed&&bms.blink)?bms.blink:(personalMood==="sleeping"&&bms.sleeping)?bms.sleeping:(personalBusy(personalMood)&&bms.thinking)?bms.thinking:(personalMood==="speaking"&&bms.speaking)?bms.speaking:(personalMood==="listening"&&bms.listening)?bms.listening:hostMascotActivePack.bitmap;
        ctx.save();ctx.scale(pixels,pixels);ctx.beginPath();ctx.arc(.5,.5,.5,0,Math.PI*2);
        const bg=ctx.createLinearGradient(0,0,0,1);bg.addColorStop(0,pal.bgTop);bg.addColorStop(1,pal.bgBottom);ctx.fillStyle=bg;ctx.fill();ctx.clip();
        ctx.translate(.5,.5+pose.hop);ctx.rotate(pose.tilt);ctx.scale(pose.scale,pose.scale);
        const ar=img.width&&img.height?img.width/img.height:1;const dw=ar>=1?1:ar,dh=ar>=1?1/ar:1;
        ctx.drawImage(img,-dw/2,-dh/2,dw,dh);ctx.restore();return}
      if(hostMascotActivePack)paintVectorMascot(ctx,hostMascotActivePack,pose,pixels)}
    function personalVisible(){return ((personalEnabled&&personalState.pack)||hostMascotActivePack)&&personalHome?.id===selected&&personalOnScreen&&!document.hidden&&!$("app").classList.contains("hidden")}
    function personalTick(now){personalFrame=0;if(!personalVisible()||personalMotion.matches)return;
      if(now-personalLastFrame>=1000/30-2){paintPersonalMascot();personalLastFrame=now}personalFrame=requestAnimationFrame(personalTick)}
    function updatePersonalAnimation(){
      if(personalFrame)cancelAnimationFrame(personalFrame);personalFrame=0;
      if(!personalVisible())return;paintPersonalMascot();if(!personalMotion.matches)personalFrame=requestAnimationFrame(personalTick)}
    function renderPersonalMascot(){
      const mood=resolvePersonalMood();if(mood!==personalMood&&personalBusy(personalMood)&&mood==="idle")personalHop=performance.now();personalMood=mood;
      const showHeader=personalHome?.id===selected&&(personalState.revision||personalState.error||hostMascotProfile);
      $("personalMascotHeader").classList.toggle("hidden",!showHeader);
      $("personalMascotCanvas").classList.toggle("hidden",!(personalState.pack||hostMascotActivePack));
      $("personalMascotEnabled").checked=personalEnabled;const error=personalState.error||"";if($("personalMascotError").textContent!==error)$("personalMascotError").textContent=error;
      syncHostMascotControls();updatePersonalAnimation();repaintThinkingMascots()}
    function setPersonalEnabled(enabled){personalEnabled=enabled;clearPersonalPack(personalState.revision,personalState.hostError);renderPersonalMascot();loadPersonalMascot()}
    $("personalMascotEnabled").onchange=()=>{const enabled=$("personalMascotEnabled").checked;try{localStorage.setItem(personalMascotKey,String(enabled))}catch{}setPersonalEnabled(enabled)};
    if($("hostMascotSelect"))$("hostMascotSelect").onchange=async()=>{const id=$("hostMascotSelect").value;if(!id)return;try{const cat=await api("/api/v1/mascots/profile",{method:"PUT",body:{activeMascotID:id}});hostMascotCatalog=cat;hostMascotProfile=cat.profile;hostMascotCatalogRev=cat.catalogRevision;await loadHostMascotCatalog()}catch{}};
    if($("hostMascotRenameBtn"))$("hostMascotRenameBtn").onclick=async()=>{const next=prompt("Mascot name (synced across Cantrip & Watch):",hostMascotProfile?.name||"Pip");if(next===null)return;try{const cat=await api("/api/v1/mascots/profile",{method:"PUT",body:{name:next}});hostMascotCatalog=cat;hostMascotProfile=cat.profile;hostMascotCatalogRev=cat.catalogRevision;renderPersonalMascot()}catch{}};
    if($("hostMascotGenerateBtn"))$("hostMascotGenerateBtn").onclick=async()=>{const desc=prompt("Describe any mascot (any creature, character, object, or art style):","");if(!desc||!desc.trim())return;const btn=$("hostMascotGenerateBtn");const prev=btn.textContent;btn.disabled=true;btn.textContent="Generating…";$("personalMascotError").textContent="";try{const res=await api("/api/v1/mascots/generate",{method:"POST",body:{prompt:desc.trim(),style:"auto",mode:"ai",activate:true}});if(res?.catalog){hostMascotCatalog=res.catalog;hostMascotProfile=res.catalog.profile;hostMascotCatalogRev=res.catalog.catalogRevision;await loadHostMascotCatalog()}}catch(e){$("personalMascotError").textContent=e.message||"Could not generate mascot."}finally{btn.disabled=false;btn.textContent=prev}};
    if($("hostMascotImportBtn")&&$("hostMascotImportInput")){$("hostMascotImportBtn").onclick=()=>$("hostMascotImportInput").click();$("hostMascotImportInput").onchange=async(ev)=>{const file=ev.target.files?.[0];ev.target.value="";if(!file)return;const title=prompt("Name for this custom mascot look:",file.name.replace(/\\.[^.]+$/,""))||"Custom Mascot";const btn=$("hostMascotImportBtn");const prev=btn.textContent;btn.disabled=true;btn.textContent="Importing…";$("personalMascotError").textContent="";try{const bytes=new Uint8Array(await file.arrayBuffer());let bin="";for(let i=0;i<bytes.length;i++)bin+=String.fromCharCode(bytes[i]);const res=await api("/api/v1/mascots/import",{method:"POST",body:{image:btoa(bin),title:title.trim()||"Custom Mascot",removeBackground:true,activate:true}});if(res?.catalog){hostMascotCatalog=res.catalog;hostMascotProfile=res.catalog.profile;hostMascotCatalogRev=res.catalog.catalogRevision;await loadHostMascotCatalog()}}catch(e){$("personalMascotError").textContent=e.message||"Could not import mascot image."}finally{btn.disabled=false;btn.textContent=prev}}};
    window.addEventListener("storage",event=>{if(event.key===personalMascotKey||event.key===null)setPersonalEnabled(readPersonalMascotEnabled());if(event.key==="cantripToken"){resetPersonalMascot();token=event.newValue||"";if(token)refresh();else pair(true)}});
    const personalObserver=typeof IntersectionObserver==="function"?new IntersectionObserver(entries=>{personalOnScreen=entries[entries.length-1]?.isIntersecting===true;updatePersonalAnimation()}):null;
    personalObserver?.observe($("personalMascotCanvas"));
    document.addEventListener("visibilitychange",updatePersonalAnimation);
    personalMotion.addEventListener("change",updatePersonalAnimation);personalDark.addEventListener("change",updatePersonalAnimation);
    mascotThinkingReady=true;repaintThinkingMascots();
    window.addEventListener("resize",()=>{updatePersonalAnimation();repaintThinkingMascots()});window.addEventListener("pagehide",resetPersonalMascot);
    async function startRemoteUI(){
      if(token){const focus=await restoreUIState();if(!token)return;pair(false);
        if(focus){$("draft").focus();if(Number.isInteger(focus.start)&&Number.isInteger(focus.end))$("draft").setSelectionRange(focus.start,focus.end)}
        refresh();
      }else pair(true);
    }
    startRemoteUI();
    </script></body></html>
    """
}

/// Where the encrypted LAN listener ended up. `requestedPort` is the pinned port, if any.
