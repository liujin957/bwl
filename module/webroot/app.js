/* bwl WebUI — 与 KernelSU 管理器 / WebUI 桥接。
 * 约定：所有系统操作都调用模块自带 CLI（/data/adb/modules/bwl/bin/bwl），不直接改文件；
 * 命令执行 100% 走 ksu.exec（管理器提供的 WebUI API）。 */
(function () {
  "use strict";

  var BIN = "/data/adb/modules/bwl/bin/bwl";
  var state = {
    ui: null,
    apps: [],            // [{pkg,label,isSystem,layers:{}}, ...]
    filter: "all",
    query: "",
    showSystem: false,
    busy: 0,
    loaded: false,
    listDirty: false, // 详情内改过层、需要在下一次关闭弹层时刷新列表
    pending: {}       // 未保存的界面修改：pkg -> {global: on|off|null, layers:{layer:on|off}}
  };
  var $ = function (id) { return document.getElementById(id); };
  var execCounter = 0;
  var ACTIVE_LAYERS = ["doze", "optstatus", "allowprohibit", "oplusdoze", "startnotify"];
  var ALL_WRITE_LAYERS = ["doze", "optstatus", "allowprohibit", "oplusdoze", "startnotify", "startup"];
  var FCM_TEMPLATE_LAYERS = ["startnotify", "startup"];

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }
  function toast(msg) {
    var el = $("toast");
    el.textContent = msg;
    el.classList.add("show");
    clearTimeout(toast._t);
    toast._t = setTimeout(function () { el.classList.remove("show"); }, 2200);
    try { if (typeof ksu !== "undefined" && ksu.toast) ksu.toast(msg); } catch (e) { /* 管理器不支持 toast 时忽略 */ }
  }
  function setBusy(delta) {
    state.busy += delta;
    if (state.busy < 0) state.busy = 0;
    document.body.classList.toggle("busy", state.busy > 0);
  }

  /* 统一执行器：ksu.exec(cmd, options, callbackName)，回调签名 (exitCode, stdout, stderr)。
   * 兼容 KernelSU Next / 管理器额外参数差异：先试 (cmd, options, cb)，失败再试 (cmd, cb)。 */
  function exec(cmd) {
    return new Promise(function (resolve) {
      var name = "_bwl_cb_" + (++execCounter) + "_" + Date.now();
      var done = false;
      function finish(errno, out, err) {
        if (done) return;
        done = true;
        try { delete window[name]; } catch (e) { window[name] = undefined; }
        resolve({ code: typeof errno === "number" ? errno : (errno ? 1 : 0), out: out || "", err: err || "" });
      }
      window[name] = finish;
      if (typeof ksu === "undefined" || !ksu || typeof ksu.exec !== "function") {
        finish(127, "", "ksu.exec 不可用（请用 KernelSU / WebUI 管理器打开本界面）");
        return;
      }
      try {
        var opts = JSON.stringify({ cwd: "/", env: { PATH: "/system/bin:/system/xbin:/vendor/bin:/usr/local/bin:/usr/bin:/bin" } });
        // WebUI-Next 文档：exec(cmd, options, callbackName)。旧 KernelSU 也接受 (cmd, options, cb)。
        ksu.exec(cmd, opts, name);
      } catch (e) {
        try { ksu.exec(cmd, name); } catch (e2) { finish(127, "", String(e2 && e2.message || e2)); }
      }
      setTimeout(function () {
        if (!done) finish(124, "", "命令超时：100 秒内没有返回（可用管理器里的终端直接运行 bwl 检查）");
      }, 100000);
    });
  }
  function q(cmd) { return "/system/bin/sh " + BIN + " " + cmd; }
  function run(cmd) { return exec(q(cmd)); }
  function shQuote(s) { return "'" + String(s).replace(/'/g, "'\\''") + "'"; }
  function runEnv(env, cmd) { return exec("/system/bin/sh -c " + shQuote(env + " " + BIN + " " + cmd + " 2>&1")); }

  /* ---------- 数据层 ---------- */
  /* 同时接受真数组与 NodeList（querySelectorAll 返回的不是 Array）。 */
  function arr(x) {
    if (Array.isArray(x)) return x;
    if (x && typeof x === "object" && typeof x.length === "number") return Array.prototype.slice.call(x, 0);
    return [];
  }
  function safeParse(text) {
    try { return JSON.parse(text); } catch (e) { return null; }
  }

  /* bwl ui 输出解析；若模块还没升级（无 ui 子命令）则回退。 */
  function loadUi() {
    return run("ui --json 2>/dev/null").then(function (r) {
      var doc = safeParse((r.out || "").trim());
      if (doc && doc.schema === "bwl.ui/1") return doc;
      return loadFallback();
    });
  }
  function loadFallback() {
    return run("status --json 2>/dev/null").then(function (r) {
      var doc = safeParse((r.out || "").trim());
      if (!doc) return null;
      return {
        schema: "bwl.ui/1",
        version: doc.version || "",
        safeMode: false,
        touched: !!doc.systemStateTouched,
        touchedNote: "",
        channel: doc.channel || "auto",
        watcher: doc.watcher || { running: false, mode: "none", pid: 0 },
        lastWrite: doc.lastWrite || { ts: 0, file: "", sha256: "" },
        backups: arr(doc.backups),
        desired: {},
        layerDesired: {},
        profiles: [],
        layers: arr(doc.layers).map(function (l) { return { id: l.id, ok: l.ok, readOnly: l.readOnly, note: l.note || "" }; }),
        packages: {},
        _legacy: true
      };
    });
  }

  /* 应用名：ksu.getPackagesInfo(JSON 数组) 返回 [{packageName, appLabel, isSystem,...}] */
  function loadAppMeta(pkgs) {
    if (!pkgs.length || typeof ksu === "undefined" || !ksu || typeof ksu.getPackagesInfo !== "function") {
      return Promise.resolve({});
    }
    var out = {};
    var chunks = [];
    for (var i = 0; i < pkgs.length; i += 150) chunks.push(pkgs.slice(i, i + 150));
    return chunks.reduce(function (p, chunk) {
      return p.then(function () {
        return new Promise(function (resolve) {
          try {
            var raw = ksu.getPackagesInfo(JSON.stringify(chunk));
            var list = safeParse(raw);
            if (arr(list).length) {
              list.forEach(function (info) {
                if (info && info.packageName) out[info.packageName] = { label: info.appLabel || info.packageName, isSystem: !!info.isSystem };
              });
            }
            resolve();
          } catch (e) { resolve(); }
        });
      });
    }, Promise.resolve()).then(function () { return out; });
  }

  function layersOnCount(layers) {
    var n = 0;
    ACTIVE_LAYERS.forEach(function (k) { if (layers[k] === "on") n++; });
    return n;
  }

  function packagesToApps(doc) {
    var map = (doc && doc.packages) || {};
    var names = Object.keys(map);
    var base = state.appMeta || {};
    var layerDesiredMap = (doc && doc.layerDesired) || {};
    return names.map(function (pkg) {
      var m = base[pkg] || {};
      var entry = map[pkg] || {};
      var desired = (doc.desired || {})[pkg] || "unset";
      var layers = entry;
      if (entry && entry.layers && typeof entry.layers === "object") layers = entry.layers;
      var layerTargets = layerDesiredMap[pkg] || {};
      var layerTargetCount = Object.keys(layerTargets).length;
      var tracked = desired === "on" || desired === "off" || layerTargetCount > 0;
      var activeOn = layersOnCount(layers);
      var isOn = activeOn > 0;
      var actual = !isOn ? "off" : (activeOn >= ACTIVE_LAYERS.length ? "on" : "partial");
      var drift = [];
      if (desired === "on" || desired === "off") {
        ALL_WRITE_LAYERS.forEach(function (k) {
          if (k === "startup" && desired === "off") return;
          if (!layerSatisfied(k, layers[k], desired)) drift.push(k);
        });
      } else if (layerTargetCount) {
        Object.keys(layerTargets).forEach(function (k) {
          if (!layerSatisfied(k, layers[k], layerTargets[k])) drift.push(k);
        });
      }
      return {
        pkg: pkg,
        label: m.label || pkg,
        isSystem: !!m.isSystem,
        desired: desired,
        tracked: tracked,
        layers: layers,
        layerTargets: layerTargets,
        layerTargetCount: layerTargetCount,
        isOn: isOn,
        activeOn: activeOn,
        activeTotal: ACTIVE_LAYERS.length,
        actual: actual,
        drift: drift
      };
    });
  }
  function getApp(pkg) {
    for (var i = 0; i < state.apps.length; i++) {
      if (state.apps[i].pkg === pkg) return state.apps[i];
    }
    return null;
  }

  function effectiveLayer(app, layer) {
    var pe = state.pending[app.pkg];
    if (pe) {
      if (pe.layers && Object.prototype.hasOwnProperty.call(pe.layers, layer)) return pe.layers[layer];
      if (pe.global === "on") return "on";
      if (pe.global === "off" && layer !== "startup") return "off";
    }
    return app.layers[layer];
  }

  function effectiveTopOn(app) {
    for (var i = 0; i < ACTIVE_LAYERS.length; i++) {
      if (effectiveLayer(app, ACTIVE_LAYERS[i]) === "on") return true;
    }
    return false;
  }

  function effectiveActiveCount(app) {
    var n = 0;
    ACTIVE_LAYERS.forEach(function (k) { if (effectiveLayer(app, k) === "on") n++; });
    return n;
  }

  function loadAll() {
    setBusy(1);
    return loadUi().then(function (doc) {
      if (!doc) throw new Error("无法读取模块状态（bwl 输出为空）");
      var names = Object.keys(doc.packages || {});
      return loadAppMeta(names).then(function (meta) {
        state.appMeta = meta;
        state.ui = doc;
        state.apps = packagesToApps(doc);
        state.loaded = true;
        renderAll();
      });
    }).catch(function (e) {
      $("sub").textContent = "读取失败";
      $("app-list").innerHTML = '<div class="empty">' + esc(e && e.message || e) + '</div>';
    }).then(function () { setBusy(-1); });
  }

  /* ---------- 渲染 ---------- */
  function renderHeader() {
    var doc = state.ui;
    var tracked = state.apps.filter(function (a) { return a.tracked; });
    var allow = state.apps.filter(function (a) { return effectiveTopOn(a); }).length;
    var freeze = state.apps.length - allow;
    $("m-tracked").textContent = String(state.apps.length);
    $("m-allow").textContent = String(allow);
    $("m-freeze").textContent = String(freeze);
    var watcherOn = doc.watcher && doc.watcher.running;
    var chip = $("guard-chip");
    chip.classList.remove("good", "warn");
    var driftN = tracked.filter(function (a) { return a.drift.length > 0; }).length;
    if (doc.safeMode) {
      chip.classList.add("warn");
      $("guard-text").textContent = "安全模式";
    } else if (doc.touched) {
      chip.classList.add("warn");
      $("guard-text").textContent = "基线异常";
    } else if (!watcherOn) {
      chip.classList.add("warn");
      $("guard-text").textContent = "守护未运行";
    } else if (driftN > 0) {
      chip.classList.add("warn");
      $("guard-text").textContent = "有 " + driftN + " 项漂移";
    } else {
      chip.classList.add("good");
      $("guard-text").textContent = "已锁定";
    }
    $("hero-pulse").classList.toggle("off", !watcherOn || doc.safeMode);
    $("hero-kicker").textContent = doc.safeMode ? "安全模式已开启，全部写入已停止" :
      (doc.touched ? "系统基线异常，写入会被门禁拒绝" :
        (watcherOn ? "漂移监听运行中 · " + (doc.watcher.mode === "inotify" ? "事件驱动" : doc.watcher.mode) : "漂移监听未运行"));
    var parts = [];
    parts.push("共 " + state.apps.length + " 个应用");
    if (driftN > 0) parts.push(driftN + " 项与目标不一致");
    if (doc.lastWrite && doc.lastWrite.ts) {
      parts.push("最近写入 " + new Date(doc.lastWrite.ts * 1000).toLocaleString());
    }
    $("hero-sub").textContent = parts.join(" · ");
    $("sub").textContent = "v" + (doc.version || "?") + " · " + (doc.channel === "dumpsys" ? "dumpsys 通道" : doc.channel === "file" ? "文件通道" : "自动通道");
  }

  function shortErr(r) {
    var t = (r.err || r.out || "").replace(/\s+/g, " ").trim();
    if (!t) return "rc=" + r.code;
    var lines = t.split(/[。\n]/).filter(Boolean);
    return lines[lines.length - 1].slice(0, 120);
  }

  function visibleApps() {
    var q = state.query.trim().toLowerCase();
    return state.apps.filter(function (a) {
      if (!state.showSystem && a.isSystem) return false;
      if (state.filter === "on" && !a.isOn) return false;
      if (state.filter === "off" && a.isOn) return false;
      if (state.filter === "tracked" && !a.tracked) return false;
      if (q) {
        if (a.pkg.toLowerCase().indexOf(q) < 0 && String(a.label).toLowerCase().indexOf(q) < 0) return false;
      }
      return true;
    }).sort(function (a, b) {
      return String(a.label).localeCompare(String(b.label), "zh-Hans-CN");
    });
  }

  function layerSummary(a) {
    var names = { doze: "Doze", optstatus: "省电", allowprohibit: "允许/禁止", oplusdoze: "本地 Doze", startnotify: "通知", startup: "自启动" };
    var on = [], off = [], na = 0;
    Object.keys(names).forEach(function (k) {
      var v = a.layers[k];
      if (v === "on") on.push(names[k]);
      else if (v === "off") off.push(names[k]);
      else na++;
    });
    var s = "";
    if (on.length) s += "允许 " + on.join("·");
    if (off.length) s += (s ? "；" : "") + "限制 " + off.join("·");
    if (!s) s = "八层均无记录";
    if (na) s += "（" + na + " 层无记录）";
    if (a.drift.length) s += " · 漂移 " + a.drift.length + " 层";
    return s;
  }

  function appTag(a) {
    if (state.pending[a.pkg]) return '<span class="tag warn">待保存</span>';
    if (a.tracked && a.drift.length) return '<span class="tag warn">待收敛</span>';
    if (a.actual === "partial") return '<span class="tag warn">部分</span>';
    if (a.tracked && a.desired === "off" && !a.isOn) return '<span class="tag off">已冻结</span>';
    return "";
  }
  function activeSummary(a) {
    var n = effectiveActiveCount(a);
    return n > 0 ? "已放行 " + n + "/" + a.activeTotal + " 层" : "未放行";
  }

  function updateAppRow(pkg) {
    var app = getApp(pkg);
    if (!app) return;
    var row = $("app-list").querySelector('.list-row[data-pkg="' + pkg + '"]');
    if (!row) return;
    var input = row.querySelector("input[data-pkg]");
    if (input) input.checked = effectiveTopOn(app);
    var title = row.querySelector(".row-title");
    if (title) title.innerHTML = esc(app.label) + (app.isSystem ? '<span class="tag">系统</span>' : '') + appTag(app);
    var sub = row.querySelector(".row-sub");
    if (sub) sub.textContent = app.pkg + " · " + activeSummary(app);
  }

  function renderApps() {
    var list = visibleApps();
    var html = "";
    if (!list.length) {
      var sysHidden = state.apps.filter(function (a) { return !state.showSystem && a.isSystem; }).length;
      html = '<div class="empty">' + (state.apps.length === 0 ? "还没有数据，点「立即收敛」或刷新重新读取" :
        (state.query ? "没有匹配的应用" : (sysHidden ? "当前筛选下没有应用（含 " + sysHidden + " 个系统应用）" : "没有应用"))) + '</div>';
    } else {
      list.forEach(function (a) {
        html += '<div class="list-row" data-pkg="' + esc(a.pkg) + '">' +
          '<span class="avatar">' + esc(String(a.label || a.pkg).slice(0, 1)) + '</span>' +
          '<span class="grow"><div class="row-title">' + esc(a.label) + (a.isSystem ? '<span class="tag">系统</span>' : '') + appTag(a) + '</div>' +
          '<div class="row-sub">' + esc(a.pkg) + ' · ' + esc(activeSummary(a)) + '</div></span>' +
          '<label class="switch" title="放行 / 未放行">' +
          '<input type="checkbox" data-pkg="' + esc(a.pkg) + '"' + (effectiveTopOn(a) ? ' checked' : '') + '>' +
          '<span class="track"><span class="knob"></span></span></label></div>';
      });
    }
    $("app-list").innerHTML = html;
    arr($("app-list").querySelectorAll(".list-row")).forEach(function (row) {
      row.addEventListener("click", function (ev) {
        if (ev.target && ev.target.closest && ev.target.closest(".switch")) return;
        openDetail(row.getAttribute("data-pkg"));
      });
    });
    arr($("app-list").querySelectorAll("input[data-pkg]")).forEach(function (el) {
      el.addEventListener("change", function (ev) {
        ev.stopPropagation();
        var pkg = el.getAttribute("data-pkg");
        setGlobalPending(pkg, el.checked ? "on" : "off");
        updateAppRow(pkg);
        refreshSummary();
      });
    });
    $("app-note").textContent = "开关表示应用当前是否在电池白名单中；可连续勾选多个应用，修改先暂存在界面，点底部「保存修改」后才会写入。" +
      "共 " + state.apps.length + " 个应用" +
      (list.length && list.length !== state.apps.length ? "，当前显示 " + list.length + " 个" : "") + "。";
  }

  function refreshSummary() {
    renderHeader();
    renderPendingBar();
  }

  function pendingSummary(pkg) {
    var pe = state.pending[pkg];
    if (!pe) return "";
    if (pe.global === "on") return "放行";
    if (pe.global === "off") return "移出白名单";
    var parts = [];
    ALL_WRITE_LAYERS.forEach(function (k) {
      if (pe.layers && Object.prototype.hasOwnProperty.call(pe.layers, k)) {
        var meta = LAYER_META[k] || { name: k };
        parts.push((meta.short || meta.name || k) + (pe.layers[k] === "on" ? " 开" : " 关"));
      }
    });
    return parts.join(" · ");
  }

  function setGlobalPending(pkg, to) {
    var app = getApp(pkg);
    if (!app) return;
    if (to === app.isOn) {
      delete state.pending[pkg];
    } else {
      state.pending[pkg] = { global: to, layers: {} };
    }
  }

  function setLayerPending(pkg, layer, to) {
    var app = getApp(pkg);
    if (!app) return false;
    if (layer === "startup" && to === "off") return false;
    var pe = state.pending[pkg];
    if (!pe) {
      pe = { global: null, layers: {} };
      state.pending[pkg] = pe;
    }
    if (pe.global) {
      var base = {};
      ALL_WRITE_LAYERS.forEach(function (k) { base[k] = effectiveLayer(app, k); });
      pe.layers = base;
      pe.global = null;
    }
    if (to === app.layers[layer]) delete pe.layers[layer];
    else pe.layers[layer] = to;
    if (!pe.global && (!pe.layers || !Object.keys(pe.layers).length)) delete state.pending[pkg];
    return true;
  }

  function applyFcmTemplate(pkg) {
    var app = getApp(pkg);
    if (!app) return false;
    var changed = false;
    FCM_TEMPLATE_LAYERS.forEach(function (layer) {
      if (effectiveLayer(app, layer) !== "on") {
        if (setLayerPending(pkg, layer, "on")) changed = true;
      }
    });
    return changed;
  }

  function pendingCommands(pkgs) {
    var onList = [], offList = [], layerCmds = [];
    pkgs.forEach(function (pkg) {
      var pe = state.pending[pkg];
      if (!pe) return;
      if (pe.global === "on") {
        onList.push(pkg);
      } else if (pe.global === "off") {
        offList.push(pkg);
      } else if (pe.layers && Object.keys(pe.layers).length) {
        var specs = [];
        ALL_WRITE_LAYERS.forEach(function (k) {
          if (Object.prototype.hasOwnProperty.call(pe.layers, k)) specs.push(k + "=" + pe.layers[k]);
        });
        var hasStartup = specs.some(function (sp) { return sp.indexOf("startup=") === 0; });
        layerCmds.push({ cmd: "layer " + pkg + " " + specs.join(" ") + (hasStartup ? " --allow-startup" : ""), env: "" });
      }
    });
    var head = [];
    if (onList.length) head.push({ cmd: "on " + onList.join(" "), env: "" });
    if (offList.length) head.push({ cmd: "off " + offList.join(" "), env: "" });
    return head.concat(layerCmds);
  }

  function layerSatisfied(layer, actual, want) {
    if (layer === "optstatus" && want === "off" && actual === "na") return true;
    return actual === want;
  }

  function verifyTargets(targets) {
    var bad = [];
    Object.keys(targets).forEach(function (pkg) {
      var pe = targets[pkg];
      var app = getApp(pkg);
      if (!app) return;
      if (pe.global === "on" || pe.global === "off") {
        ACTIVE_LAYERS.forEach(function (k) {
          if (app.layers[k] !== pe.global) bad.push(pkg + "·" + k + "=" + app.layers[k]);
        });
      } else if (pe.layers) {
        Object.keys(pe.layers).forEach(function (k) {
          if (!layerSatisfied(k, app.layers[k], pe.layers[k])) bad.push(pkg + "·" + k + "=" + app.layers[k]);
        });
      }
    });
    return bad;
  }

  function savePending(pkgs) {
    if (!pkgs) pkgs = Object.keys(state.pending);
    pkgs = pkgs.filter(function (p) { return !!state.pending[p]; });
    if (!pkgs.length) { renderPendingBar(); return; }
    var cmds = pendingCommands(pkgs);
    var targets = {};
    pkgs.forEach(function (p) { targets[p] = state.pending[p]; });
    if (!cmds.length) {
      pkgs.forEach(function (p) { delete state.pending[p]; });
      renderAll();
      return;
    }
    // 保存一开始就从界面清掉待保存项，避免"已经在写、底部还显示待保存"。
    pkgs.forEach(function (p) { delete state.pending[p]; });
    renderHeader();
    renderApps();
    renderPendingBar();
    setBusy(1);
    var failed = null;
    var chain = Promise.resolve(true);
    cmds.forEach(function (item) {
      chain = chain.then(function (ok) {
        if (!ok) return false;
        return run(item.cmd + " 2>&1").then(function (r) {
          if (r.code !== 0) { failed = r; return false; }
          return true;
        });
      });
    });
    function verifyAfterSave(attempt) {
      return loadAll().then(function () {
        if (failed) return [];
        var bad = verifyTargets(targets);
        if (!bad.length || attempt >= 5) return bad;
        return new Promise(function (resolve) { setTimeout(resolve, 200); }).then(function () {
          return verifyAfterSave(attempt + 1);
        });
      });
    }
    chain.then(function () {
      if (failed) {
        return loadAll().then(function () { toast("保存失败：" + shortErr(failed)); });
      }
      return verifyAfterSave(0).then(function (bad) {
        if (bad.length) toast("部分修改未生效：" + bad.slice(0, 2).join("、"));
        else toast("已保存修改");
      });
    }).then(function () { setBusy(-1); });
  }

  function discardAllPending() {
    state.pending = {};
    renderAll();
  }

  function discardAppPending(pkg) {
    delete state.pending[pkg];
    state.listDirty = true;
    refreshSummary();
  }

  function renderPendingBar() {
    var bar = $("pending-bar");
    var keys = Object.keys(state.pending);
    if (!keys.length) {
      bar.hidden = true;
      document.body.classList.remove("has-pending");
      return;
    }
    bar.hidden = false;
    document.body.classList.add("has-pending");
    $("pending-title").textContent = "已修改 " + keys.length + " 个应用";
    var html = "";
    keys.map(function (pkg) {
      var app = getApp(pkg);
      return { pkg: pkg, label: app ? app.label : pkg, sum: pendingSummary(pkg) };
    }).sort(function (x, y) {
      return String(x.label).localeCompare(String(y.label), "zh-Hans-CN");
    }).forEach(function (it) {
      html += '<button class="pending-chip" type="button" data-pending-pkg="' + esc(it.pkg) + '">' + esc(it.label) + " · " + esc(it.sum) + '</button>';
    });
    $("pending-chips").innerHTML = html;
  }

  var LAYER_META = {
    doze: { name: "Doze 豁免", short: "Doze", desc: "AOSP 系统的 Doze 白名单，系统休眠时不限制其后台" },
    invalid: { name: "无效名单", short: "无效", desc: "只读诊断：命中表示系统判定该应用不在白名单" },
    optstatus: { name: "省电优化状态", short: "省电", desc: "电池应用耗电页的「不优化 / 自动优化」值" },
    allowprohibit: { name: "允许 / 禁止名单", short: "允许/禁止", desc: "系统定期重检时据此决定是否加回 Doze" },
    oplusdoze: { name: "本地 Doze 表", short: "本地 Doze", desc: "ColorOS 自己的 Doze 快应用名单" },
    startnotify: { name: "通知与启动白名单", short: "通知", desc: "通知、自启动相关三个文件（not_restrict / startinfo_white / notify_whitelist）" },
    startup: { name: "自启动限制", short: "自启动", desc: "只支持开启（移除 <prevent> 限制）；关闭不会新增限制" },
    rompreset: { name: "ROM 预置名单", short: "ROM", desc: "只读参考，系统会按它把应用加回 Doze" }
  };
  var LAYERS_ORDER = ["doze", "allowprohibit", "oplusdoze", "startnotify", "optstatus", "startup", "invalid", "rompreset"];

  function openDetail(pkg) {
    var app = getApp(pkg);
    if (!app) return;
    var actualLabel = app.actual === "on" ? "已放行" : app.actual === "partial" ? "部分放行" : "未放行";
    var html = '<div class="detail-head"><span class="avatar">' + esc(String(app.label || pkg).slice(0, 1)) + '</span><div><div class="row-title" style="font-size:18px">' + esc(app.label || pkg) + '</div><div class="detail-pkg">' + esc(pkg) + ' · ' + (app.isSystem ? "系统应用" : "用户应用") + '</div></div></div>';
    var targetLabel = app.desired === "unset" ? (app.layerTargetCount ? "逐层" : "未设置") : (app.desired === "on" ? "放行" : "冻结");
    html += '<div class="metrics" style="margin-top:12px;padding-top:12px"><div class="metric"><div class="num" style="font-size:16px">' + targetLabel + '</div><div class="lbl">目标状态</div></div>' +
      '<div class="metric"><div class="num" style="font-size:16px">' + actualLabel + '</div><div class="lbl">当前状态</div></div>' +
      '<div class="metric"><div class="num" style="font-size:16px">' + app.drift.length + '</div><div class="lbl">漂移层</div></div></div>';
    html += '<div class="fcm-card"><div class="fcm-head"><span class="row-title" style="font-size:15px">FCM 推送模板</span><span class="tag info">最小</span></div>' +
      '<div class="row-sub" style="white-space:normal">参照 Twitter 当前设置：开启通知白名单（not_restrict / startinfo_white / notify_whitelist）并确保自启动层 on（移除 prevent 限制），不改 Doze、省电与允许名单。</div>' +
      '<button class="btn small" id="fcm-template" type="button">启用 FCM 推送模板</button></div>';
    html += '<div class="sheet-list">';
    LAYERS_ORDER.forEach(function (id) {
      var v = app.layers[id];
      var eff = effectiveLayer(app, id);
      var meta = LAYER_META[id] || { name: id, desc: "" };
      var isRo = (id === "invalid" || id === "rompreset");
      var tag = v === "on" ? '<span class="tag on">on</span>' : v === "off" ? '<span class="tag off">off</span>' : '<span class="tag">' + esc(v || "na") + '</span>';
      html += '<div class="list-row"><span class="grow"><span class="row-title" style="font-size:14px">' + esc(meta.name) + '</span><span class="row-sub" style="white-space:normal">' + esc(meta.desc) + '</span></span>' + tag;
      if (!isRo) {
        html += '<label class="switch" title="配置该层"><input type="checkbox" data-layer="' + id + '"' + (eff === "on" ? ' checked' : '') + '><span class="track"><span class="knob"></span></span></label>';
      }
      html += '</div>';
    });
    html += '</div>';
    html += '<p class="notice">勾选只改界面；点「保存修改」后才写入。单独改层会保存逐层目标，重启或漂移后会按该目标自动收敛。</p>';
    var buttons = [];
    if (state.pending[pkg]) {
      buttons.push({ label: "取消修改", cls: "ghost", act: function () { discardAppPending(pkg); openDetail(pkg); } });
      buttons.push({ label: "保存修改", cls: "", act: function () { closeSheet(); savePending([pkg]); } });
    } else {
      buttons.push({ label: "关闭", cls: "ghost", act: closeSheet });
    }
    openSheet(app.label || pkg, html, buttons, {});
    var tpl = $("sheet").querySelector("#fcm-template");
    if (tpl) tpl.addEventListener("click", function () {
      var changed = applyFcmTemplate(pkg);
      if (!changed) toast("已在 FCM 推送模板所需的白名单中");
      refreshSummary();
      state.listDirty = true;
      openDetail(pkg);
    });
    arr($("sheet").querySelectorAll("input[data-layer]")).forEach(function (el) {
      el.addEventListener("change", function (ev) {
        ev.stopPropagation();
        var layer = el.getAttribute("data-layer");
        var to = el.checked ? "on" : "off";
        if (layer === "startup" && to === "off") {
          toast("自启动层只支持开启（移除限制）");
          openDetail(pkg);
          return;
        }
        setLayerPending(pkg, layer, to);
        refreshSummary();
        state.listDirty = true;
        openDetail(pkg);
      });
    });
  }

  function renderProtect() {
    var doc = state.ui;
    $("p-watcher-sub").textContent = doc.watcher && doc.watcher.running ?
      "运行中 · " + (doc.watcher.mode === "inotify" ? "事件驱动（inotifyd）" : doc.watcher.mode) + " · pid " + doc.watcher.pid :
      "未运行";
    $("p-watch-btn").textContent = doc.watcher && doc.watcher.running ? "停止" : "启动";
    $("p-watch-btn").onclick = function () {
      var running = doc.watcher && doc.watcher.running;
      if (running) {
        openSheet("停止漂移监听", '<p class="sheet-text">停止后，系统改写白名单时不会再自动收敛，直到你手动再次启动或重启。</p>', [
          { label: "取消", cls: "ghost", act: closeSheet },
          { label: "停止监听", cls: "danger", act: function () { closeSheet(); doWatch("stop"); } }
        ]);
      } else doWatch("start");
    };
    $("p-safe-sub").textContent = doc.safeMode ? "已开启（" + (doc.safeModeReason || "safe-mode") + "）— 全部写入已停止" : "开启后停止全部写入并停掉监听";
    $("p-safe").checked = !!doc.safeMode;
    $("p-safe").onchange = function () {
      if ($("p-safe").checked) {
        doSafe("on").then(function (ok) { if (!ok) $("p-safe").checked = false; });
      } else {
        $("p-safe").checked = true;
        openSheet("退出安全模式", '<p class="sheet-text">退出后写入能力恢复；漂移监听需要手动重新启动或重启手机。</p>', [
          { label: "取消", cls: "ghost", act: function () { $("p-safe").checked = true; closeSheet(); } },
          { label: "退出安全模式", cls: "danger", act: function () { closeSheet(); doSafe("off"); } }
        ]);
      }
    };
    $("p-touched-tag").className = "tag " + (doc.touched ? "warn" : "on");
    $("p-touched-tag").textContent = doc.touched ? "不一致" : "正常";
    $("p-touched-sub").textContent = doc.touched ?
      "系统文件元数据与基线不一致，写入会被门禁拒绝。" + (doc.touchedNote ? " " + doc.touchedNote : "") :
      "系统层文件与安装时基线一致。";
    $("p-channel-sub").textContent = doc.channel === "dumpsys" ? "dumpsys deviceidle whitelist（系统自己写）" :
      doc.channel === "file" ? "原地写文件（离线或系统无 dumpsys）" : "自动（探测 dumpsys）";
    var orig = arr(doc.backups).filter(function (b) { return b.id === "orig"; })[0];
    $("orig-sub").textContent = orig ? ("已建立 · " + orig.files + " 个文件" + (orig.ts ? " · " + new Date(orig.ts * 1000).toLocaleString() : "")) : "尚未建立 · 点下方备份";
    $("btn-backup").onclick = function () {
      setBusy(1);
      run("backup 2>&1").then(function (r) {
        setBusy(-1);
        if (r.code === 0) { toast("已创建快照"); return loadAll(); }
        toast("备份失败：" + shortErr(r));
      });
    };
    $("btn-revert").onclick = function () {
      openSheet("恢复原始快照", '<p class="sheet-text">将把全部可写层的文件内容改回安装时的状态，并清除当前的白名单改动。此操作只回写文件内容，不改属主、权限与 SELinux 标签。</p>' +
        '<label class="sheet-check"><input type="checkbox" id="revert-confirm"><span>我确认要把八层白名单恢复为安装时的原始内容</span></label>', [
        { label: "取消", cls: "ghost", act: closeSheet },
        { label: "恢复原始快照", cls: "danger", act: function () {
          if (!$("revert-confirm").checked) { toast("请先勾选确认"); return; }
          closeSheet();
          setBusy(1);
          run("revert-all --force 2>&1").then(function (r) {
            setBusy(-1);
            toast(r.code === 0 ? "已恢复原始快照" : "恢复失败：" + shortErr(r));
            loadAll();
          });
        } }
      ]);
    };
    $("btn-doctor2").onclick = function () { showDoctor(); };
    $("btn-refresh").onclick = function () { toast("正在重新读取…"); loadAll(); };
  }

  function doWatch(action) {
    setBusy(1);
    run("watch " + action + " 2>&1").then(function (r) {
      setBusy(-1);
      toast(r.code === 0 ? (action === "start" ? "监听已启动" : "监听已停止") : "操作失败：" + shortErr(r));
      loadAll();
    });
  }
  function doSafe(action) {
    setBusy(1);
    return new Promise(function (resolve) {
      var script = action === "on" ? "/data/adb/modules/bwl/safe-mode/on.sh manual" : "/data/adb/modules/bwl/safe-mode/off.sh";
      exec("/system/bin/sh " + script + " 2>&1").then(function (r) {
        setBusy(-1);
        if (action === "off" && r.code !== 0) {
          openSheet("安全模式未解除", '<p class="sheet-text">解除安全模式失败。可能是模块目录里的硬开关（safe-mode/ON）或 KernelSU 的模块禁用标记仍存在，请到管理器里启用模块后再试。</p><div class="sheet-pre">' + esc(r.out || r.err || "") + '</div>', [{ label: "知道了", act: closeSheet }]);
          resolve(false);
        } else {
          toast(r.code === 0 ? (action === "on" ? "安全模式已开启" : "安全模式已关闭") : "操作失败：" + shortErr(r));
          loadAll();
          resolve(r.code === 0);
        }
      });
    });
  }

  function renderSystem() {
    var doc = state.ui;
    var html = "";
    LAYERS_ORDER.forEach(function (id) {
      var info = arr(doc.layers).filter(function (l) { return l.id === id; })[0] || {};
      var meta = LAYER_META[id] || { name: id, desc: "" };
      html += '<div class="split" style="display:block"><div style="display:flex;justify-content:space-between;align-items:center;gap:8px"><div class="t">' + esc(meta.name) + '</div>' +
        (info.readOnly ? '<span class="tag">只读</span>' : '<span class="tag info">可写</span>') + '</div>' +
        '<div class="s">' + esc(meta.desc) + '</div></div>';
    });
    $("layers-list").innerHTML = html;
    var lw = doc.lastWrite || {};
    if (lw.ts) {
      $("last-write").innerHTML = '<div class="split"><div><div class="t">' + esc(lw.file || "未知文件") + '</div><div class="s">' + new Date(lw.ts * 1000).toLocaleString() + ' · ' + esc(String(lw.sha256 || "").slice(0, 12)) + '…</div></div></div>';
    } else {
      $("last-write").innerHTML = '<div class="empty">还没有写入记录</div>';
    }
    $("about").innerHTML = '<div class="split"><div><div class="t">电池白名单锁</div><div class="s">模块版本 v' + esc(doc.version || "?") + ' · KernelSU WebUI</div></div></div>' +
      '<div class="split"><div><div class="t">数据范围</div><div class="s">' + state.apps.length + ' 个应用有记录 · ' + Object.keys(doc.packages || {}).length + ' 个包</div></div></div>';
  }

  function renderAll() {
    renderHeader();
    renderApps();
    renderPendingBar();
    renderProtect();
    renderSystem();
  }

  /* ---------- 弹层 ---------- */
  var sheetDismiss = null;
  function openSheet(title, bodyHtml, buttons, opts) {
    opts = opts || {};
    sheetDismiss = opts.onDismiss || null;
    $("sheet-title").textContent = title;
    $("sheet").className = "sheet" + (opts.className ? " " + opts.className : "");
    var body = $("sheet-body");
    body.innerHTML = bodyHtml;
    if (buttons && buttons.length) {
      var bar = document.createElement("div");
      bar.className = "sheet-actions";
      buttons.forEach(function (b) {
        var el = document.createElement("button");
        el.type = "button";
        el.className = "btn " + (b.cls || "");
        el.textContent = b.label;
        el.addEventListener("click", b.act);
        bar.appendChild(el);
      });
      body.appendChild(bar);
    }
    $("backdrop").classList.add("open");
    $("sheet").classList.add("open");
    $("sheet").setAttribute("aria-hidden", "false");
    document.body.classList.add("sheet-open");
  }
  function closeSheet() {
    sheetDismiss = null;
    $("sheet").className = "sheet";
    $("backdrop").classList.remove("open");
    $("sheet").classList.remove("open");
    $("sheet").setAttribute("aria-hidden", "true");
    document.body.classList.remove("sheet-open");
    if (state.listDirty) {
      state.listDirty = false;
      renderApps();
    }
  }
  function dismissSheet() {
    var fn = sheetDismiss;
    if (fn) {
      sheetDismiss = null;
      fn();
    } else {
      closeSheet();
    }
  }
  $("backdrop").addEventListener("click", dismissSheet);

  function showDoctor() {
    setBusy(1);
    run("doctor 2>&1").then(function (r) {
      setBusy(-1);
      openSheet("健康检查", '<p class="sheet-text">' + (r.code === 0 ? "检查通过，没有发现问题。" : "发现需要留意的问题，详见下方。") + '</p><div class="sheet-pre">' + esc(r.out || r.err || "") + '</div>', [{ label: "关闭", cls: "ghost", act: closeSheet }]);
    });
  }

  /* ---------- 事件绑定 ---------- */
  arr(document.querySelectorAll(".tab")).forEach(function (t) {
    t.addEventListener("click", function () {
      arr(document.querySelectorAll(".tab")).forEach(function (x) { x.classList.remove("active"); });
      t.classList.add("active");
      var id = t.getAttribute("data-page");
      arr(document.querySelectorAll(".page")).forEach(function (p) { p.classList.toggle("active", p.id === id); });
      window.scrollTo({ top: 0, behavior: "smooth" });
    });
  });
  arr(document.querySelectorAll(".chip-btn")).forEach(function (c) {
    c.addEventListener("click", function () {
      arr(document.querySelectorAll(".chip-btn")).forEach(function (x) { x.classList.remove("active"); });
      c.classList.add("active");
      state.filter = c.getAttribute("data-f");
      renderApps();
    });
  });
  $("search").addEventListener("input", function () {
    state.query = $("search").value;
    renderApps();
  });
  $("show-sys").addEventListener("change", function () {
    state.showSystem = $("show-sys").checked;
    renderApps();
  });
  $("btn-apply").addEventListener("click", function () {
    if (Object.keys(state.pending).length) { toast("请先保存或取消当前修改"); return; }
    setBusy(1);
    run("apply --dry-run 2>&1").then(function (r) {
      setBusy(-1);
      var drift = (r.out || "").match(/DRIFT\s+(\S+)/g) || [];
      if (!drift.length) { toast("没有需要收敛的漂移"); return loadAll(); }
      openSheet("立即收敛", '<p class="sheet-text">将按当前目标状态纠正 ' + drift.length + ' 个漂移应用（只改不一致的层）。</p><div class="sheet-pre">' + esc(String(r.out || "").trim()) + '</div>', [
        { label: "取消", cls: "ghost", act: closeSheet },
        { label: "开始收敛", act: function () {
          closeSheet(); setBusy(1);
          run("apply 2>&1").then(function (r2) {
            setBusy(-1);
            toast(r2.code === 0 ? "已收敛" : "收敛失败：" + shortErr(r2));
            loadAll();
          });
        } }
      ]);
    });
  });
  $("btn-doctor").addEventListener("click", showDoctor);
  $("pending-cancel").addEventListener("click", discardAllPending);
  $("pending-save").addEventListener("click", function () { savePending(); });
  $("pending-chips").addEventListener("click", function (ev) {
    var b = ev.target && ev.target.closest ? ev.target.closest("[data-pending-pkg]") : null;
    if (b) openDetail(b.getAttribute("data-pending-pkg"));
  });

  /* ---------- 启动 ---------- */
  function boot() {
    if (typeof ksu === "undefined") { demo(); return; }
    loadAll();
  }
  function demo() {
    state.ui = {
      schema: "bwl.ui/1", version: "0.4.1", safeMode: false, safeModeReason: "", touched: false, touchedNote: "",
      channel: "dumpsys", watcher: { running: true, mode: "inotify", pid: 1 },
      lastWrite: { ts: 0, file: "", sha256: "" }, backups: [{ id: "orig", ts: 0, files: 9 }], desired: {},
      layers: LAYERS_ORDER.map(function (id) { return { id: id, ok: true, readOnly: id === "invalid" || id === "rompreset" }; }),
      packages: {
        "com.tencent.mm": { doze: "on", invalid: "on", optstatus: "na", allowprohibit: "off", oplusdoze: "off", startnotify: "on", startup: "off", rompreset: "on" },
        "com.omarea.vtools": { doze: "on", invalid: "off", optstatus: "on", allowprohibit: "on", oplusdoze: "off", startnotify: "off", startup: "on", rompreset: "na" },
        "com.tianqianguai.xtq": { doze: "off", invalid: "on", optstatus: "off", allowprohibit: "off", oplusdoze: "off", startnotify: "off", startup: "on", rompreset: "na" }
      }
    };
    state.appMeta = { "com.tencent.mm": { label: "微信", isSystem: false }, "com.omarea.vtools": { label: "Scene", isSystem: false }, "com.tianqianguai.xtq": { label: "天气安抚", isSystem: false } };
    state.apps = packagesToApps(state.ui);
    state.loaded = true;
    renderAll();
    $("demo-banner").innerHTML = '<p class="notice warn">预览模式：未连接 KernelSU，数据为样例。</p>';
  }

  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", boot);
  else boot();
})();
