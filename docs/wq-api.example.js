// Copy to the app Documents/wq-api.js, then restart the server.
// Runs inside WQ Files, so wq.* carries its sandbox grants.
function handle(req) {
  var q = req.params || {}, root = q.p || q.under;
  if (req.path !== "/api/grep") return null;
  if (!root) return {status:400, type:"application/json", body:JSON.stringify({ok:false,error:"p required"})};
  var re; try { re = new RegExp(q.pattern || ".", "i"); }
  catch (e) { return {status:400, type:"application/json", body:JSON.stringify({ok:false,error:"bad pattern"})}; }
  var exts = (q.ext || "json,js,plist,html,txt").toLowerCase().split(",");
  var max = parseInt(q.max || "100", 10), depth = parseInt(q.depth || "6", 10);
  var hits = [], scanned = 0;
  function walk(p, level) {
    if (level > depth || hits.length >= max) return;
    var items; try { items = JSON.parse(wq.listJSON(p)); } catch (e) { return; }
    for (var i = 0; items && i < items.length; i++) {
      var it = items[i]; if (!it || !it.name) continue;
      var child = p + "/" + it.name;
      if (it.kind === "dir") { walk(child, level + 1); continue; }
      var dot = it.name.lastIndexOf("."), ext = dot < 0 ? "" : it.name.slice(dot + 1).toLowerCase();
      if (exts.indexOf(ext) < 0) continue;
      scanned++;
      var text; try { text = wq.readText(child, 262144); } catch (e) { continue; }
      if (!text) continue;
      var m = text.match(re);
      if (m) hits.push({path: child, match: String(m[0]).slice(0, 120)});
      if (hits.length >= max) return;
    }
  }
  walk(root, 0);
  return {status:200, type:"application/json", body: JSON.stringify({ok:true, scanned:scanned, count:hits.length, hits:hits})};
}
