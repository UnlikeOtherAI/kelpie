#include "page_tools.h"
#include "kelpie/response_helpers.h"
#include <string_view>

namespace kelpie::linuxapp {
namespace {
using json = nlohmann::json;

// Evaluate once through the existing lease-aware native handler. Only the
// literal JSON argument is supplied by the caller, never the script body.
void PageTool(DesktopRouter& router, const char* name, const char* script) {
  router.Register(name, [&router, script](const json& params) {
    json request = json::object();
    for (auto key : {"tabId", "generation", "timeout", "windowId"})
      if (params.contains(key)) request[key] = params.at(key);
    request["expression"] = std::string("((args) => {") + script + "})(" +
        params.dump(-1, ' ', true) + ")";
    auto reply = router.Dispatch("evaluate", request).body;
    if (!reply.value("success", false)) return reply;
    if (!reply.contains("result") || !reply["result"].is_object())
      return ErrorResponse("ELEMENT_NOT_FOUND", "No matching element in this document.");
    auto value = reply["result"];
    value["tab"] = reply["tab"];
    return SuccessResponse(value);
  });
}
}

void RegisterPageTools(DesktopRouter& router) {
  router.Register("get-renderer", [](const json&) {
    return SuccessResponse({{"current","chromium"},{"available",{"chromium"}}});
  });
  PageTool(router, "get-links", R"JS(
    const links = document.querySelectorAll('a[href]');
    return {count:links.length, links:Array.from(links).slice(0,200).map(link => ({
      href:link.href, text:(link.textContent || '').trim().substring(0,200)
    }))};
  )JS");
  PageTool(router, "scroll2", R"JS(
    if (!args.selector) return null;
    const node = document.querySelector(args.selector);
    if (!node) return null;
    const block = args.position === 'top' ? 'start' : args.position === 'bottom' ? 'end' : 'center';
    const initial = node.getBoundingClientRect();
    node.scrollIntoView({block, inline:'nearest', behavior:'instant'});
    const {x,y,width,height} = node.getBoundingClientRect();
    return {element:{tag:node.localName, visible:y >= 0 && y + height <= innerHeight,
        rect:{x,y,width,height}}, scrollsPerformed:Number(x!==initial.x || y!==initial.y), viewport:{width:innerWidth,height:innerHeight}};
  )JS");
  PageTool(router, "get-iframes", R"JS(
    const iframes = Array.from(document.querySelectorAll('iframe'), (f, id) => {
      const {x,y,width,height} = f.getBoundingClientRect();
      let crossOrigin = true;
      try { crossOrigin = !f.contentDocument; } catch {}
      const parts = [];
      for (let el=f; el; el=el.parentElement) {
        if (el.id) { parts.unshift('#'+CSS.escape(el.id)); break; }
        let position=1;
        for (let n=el.previousElementSibling; n; n=n.previousElementSibling)
          if (n.localName===el.localName) position++;
        parts.unshift(el.localName+':nth-of-type('+position+')');
      }
      return {id, src:f.src, name:f.name, selector:parts.join(' > '),
              rect:{x,y,width,height}, visible:width>0 && height>0, crossOrigin};
    });
    return {iframes,count:iframes.length};
  )JS");
  PageTool(router, "get-shadow-roots", R"JS(
    const hosts = [];
    for (const el of document.querySelectorAll('*')) {
      if (!el.shadowRoot) continue;
      hosts.push({selector:el.localName+(el.id ? '#'+CSS.escape(el.id) : ''), tag:el.localName,
                  mode:'open', childCount:el.shadowRoot.childElementCount});
    }
    return {hosts, count:hosts.length};
  )JS");
  PageTool(router, "query-shadow-dom", R"JS(
    if (!args.hostSelector || !args.shadowSelector) return null;
    const host = document.querySelector(args.hostSelector);
    if (!host) return {found:false,error:'Host element not found'};
    const roots = [host.shadowRoot];
    for (const root of roots) {
      if (!root) continue;
      const el = root.querySelector(args.shadowSelector);
      if (el) {
        const {x,y,width,height} = el.getBoundingClientRect();
        return {found:true,element:{tag:el.localName, text:el.textContent.trim().slice(0,100),
          shadowHost:args.hostSelector, rect:{x,y,width,height}, visible:width>0 && height>0,
          interactable:el.matches('a,button,input,select,textarea')}};
      }
      if (args.pierce !== false)
        for (const child of root.querySelectorAll('*')) if (child.shadowRoot) roots.push(child.shadowRoot);
    }
    return {found:false};
  )JS");
  PageTool(router, "get-resource-timeline", R"JS(
    const nav = performance.getEntriesByType('navigation')[0];
    const resources = performance.getEntriesByType('resource').map(e => {
      let type = e.initiatorType;
      if (type === 'xmlhttprequest') type = 'xhr';
      else if (type === 'img' || e.contentType?.startsWith('image/')) type = 'image';
      else if (e.contentType === 'text/css') type = 'stylesheet';
      else if (e.contentType?.startsWith('font/')) type = 'font';
      return {url:e.name, type, status:e.responseStatus || null, start:Math.round(e.startTime),
              end:Math.round(e.startTime + e.duration)};
    });
    return {pageUrl:location.href, navigationStart:new Date(performance.timeOrigin).toISOString(),
      domContentLoaded:Math.round(nav?.domContentLoadedEventEnd || 0),
      domComplete:Math.round(nav?.domComplete || 0), loadEvent:Math.round(nav?.loadEventEnd || 0), resources};
  )JS");
  PageTool(router, "hide-highlight", R"JS(
    document.querySelector('html > div[data-kelpie-highlight-ring]')?.remove();
    return {hidden:true};
  )JS");
  PageTool(router, "highlight", R"JS(
    if (!args.selector) return null;
    const target = document.querySelector(args.selector);
    if (!target) return null;
    const bounds = target.getBoundingClientRect();
    const pad = Math.min(100, Math.max(0, Number(args.padding ?? 4)));
    const color = CSS.supports('color', args.color || '') ? args.color : '#ef4444';
    const rect = {x:bounds.x-pad,y:bounds.y-pad,width:bounds.width+2*pad,height:bounds.height+2*pad};
    document.querySelector('html > div[data-kelpie-highlight-ring]')?.remove();
    const ring = document.createElement('div');
    ring.setAttribute('data-kelpie-highlight-ring', '');
    Object.assign(ring.style, {pointerEvents:'none',position:'absolute',zIndex:'2147483647',
      left:(rect.x+scrollX)+'px',top:(rect.y+scrollY)+'px',width:rect.width+'px',height:rect.height+'px',
      border:Math.max(1, Math.min(20, Number(args.thickness ?? 2)))+'px solid '+color,
      borderRadius:'8px',boxSizing:'border-box'});
    document.documentElement.append(ring);
    if (!matchMedia('(prefers-reduced-motion: reduce)').matches && args.animation !== 'none') {
      ring.animate([{opacity:0,transform:'scale(1.08)'},{opacity:1,transform:'scale(1)'}],
          {duration:180,iterations:args.animation==='pulse' ? 3 : 1});
    }
    if (args.durationMs !== 0)
      setTimeout(() => ring.remove(), Math.min(30000,Math.max(100,Number(args.durationMs ?? 2000))));
    return {selector:args.selector,rect,color};
  )JS");
}
}
