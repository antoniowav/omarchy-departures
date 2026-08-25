// ResRobot v2.1 (Trafiklab). Two endpoints: location.name resolves a typed
// stop name to a stop id; departureBoard lists departures from that id.
// Times are local Swedish wall-clock; built with the Date component
// constructor to avoid engine-dependent string parsing.

// The accessId key is NOT part of these URLs: curl appends it at request time
// from the process environment ({{API_KEY:url}}), so the key never appears in
// any process argv.
function lookupUrl(input) {
  return "https://api.resrobot.se/v2.1/location.name?input=" + encodeURIComponent(input)
    + "&format=json&maxNo=5"
}

function boardUrl(stopId, minutes, max) {
  return "https://api.resrobot.se/v2.1/departureBoard?id=" + encodeURIComponent(stopId)
    + "&format=json&duration=" + (minutes || 60)
    + "&maxJourneys=" + (max || 20)
}

function parseLookup(raw) {
  try {
    var data = JSON.parse(String(raw || ""))
    var list = data.stopLocationOrCoordLocation || []
    var out = []
    for (var i = 0; i < list.length; i++) {
      var s = list[i].StopLocation
      if (!s || !s.extId || !s.name) continue
      out.push({ extId: String(s.extId), name: String(s.name) })
    }
    return out
  } catch (e) {
    return []
  }
}

function toMs(dateStr, timeStr) {
  var d = String(dateStr || "").split("-")
  var t = String(timeStr || "").split(":")
  if (d.length !== 3 || t.length < 2) return NaN
  return new Date(
    parseInt(d[0], 10), parseInt(d[1], 10) - 1, parseInt(d[2], 10),
    parseInt(t[0], 10), parseInt(t[1], 10), parseInt(t[2] || "0", 10)
  ).getTime()
}

// "Farsta Strand T-bana (Stockholm kn)" → "Farsta Strand T-bana"
function cleanName(name) {
  return String(name || "").replace(/\s*\([^)]*\)\s*$/, "")
}

function glyphFor(cat) {
  var raw = String(cat || "")
  // Västtrafik transport modes arrive as words; ResRobot as category codes.
  var word = raw.toLowerCase()
  if (word === "tram") return ""
  if (word === "train") return ""
  if (word === "ferry") return ""
  if (word === "metro") return ""
  if (word === "bus") return ""

  var c = raw.charAt(0).toUpperCase()
  if (c === "U") return ""      // metro
  if (c === "J") return ""      // train
  if (c === "S") return ""      // tram
  if (c === "F") return ""      // ferry
  return ""                     // bus (B and everything else)
}

function parseBoard(raw) {
  try {
    var data = JSON.parse(String(raw || ""))
    var list = data.Departure || []
    var out = []
    for (var i = 0; i < list.length; i++) {
      var x = list[i]
      var p = x.ProductAtStop || {}
      var schedMs = toMs(x.date, x.time)
      if (isNaN(schedMs)) continue
      var rtMs = (x.rtDate || x.rtTime) ? toMs(x.rtDate || x.date, x.rtTime || x.time) : NaN
      out.push({
        line: String(p.displayNumber || p.num || "").trim(),
        cat: String(p.catOutS || p.catOut || "").trim(),
        direction: cleanName(x.direction),
        cancelled: x.cancelled === true,
        schedMs: schedMs,
        ms: isNaN(rtMs) ? schedMs : rtMs,
        delayMin: isNaN(rtMs) ? 0 : Math.round((rtMs - schedMs) / 60000)
      })
    }
    out.sort(function(a, b) { return a.ms - b.ms })
    return out
  } catch (e) {
    return []
  }
}

// Departures already gone are noise; ones leaving within reach stay.
function upcoming(departures, nowMs, max) {
  var out = []
  for (var i = 0; i < departures.length && out.length < max; i++) {
    if (departures[i].ms >= nowMs - 30000) out.push(departures[i])
  }
  return out
}

function countdownMin(ms, nowMs) {
  return Math.max(0, Math.round((ms - nowMs) / 60000))
}

function countdownText(ms, nowMs) {
  var m = countdownMin(ms, nowMs)
  if (m <= 0) return "now"
  if (m >= 60) return Math.floor(m / 60) + " h " + (m % 60) + " min"
  return m + " min"
}

function clockText(ms) {
  var d = new Date(ms)
  var h = String(d.getHours())
  var m = String(d.getMinutes())
  if (h.length < 2) h = "0" + h
  if (m.length < 2) m = "0" + m
  return h + ":" + m
}

function maxShown(setting) {
  var n = parseInt(String(setting), 10)
  return isNaN(n) ? 8 : Math.max(1, Math.min(20, n))
}

// ResRobot keeps a two-minute floor to stay inside Trafiklab's free
// 30k calls/month. Västtrafik quotas are per-app and realtime estimates
// actually change minute to minute, so it may go down to one.
function refreshMinutes(setting, provider) {
  var floor = normalizedProvider(provider) === "vasttrafik" ? 1 : 2
  var n = parseInt(String(setting), 10)
  return isNaN(n) ? 2 : Math.max(floor, Math.min(30, n))
}


// ---- Västtrafik (Planera Resa v4). OAuth2 client-credentials token, then
// stop-area lookup by text and a departures board per stop-area GID.
// estimatedTime carries the realtime prediction To Go shows.

var VT_TOKEN_URL = "https://ext-api.vasttrafik.se/token"

function vtLookupUrl(query) {
  return "https://ext-api.vasttrafik.se/pr/v4/locations/by-text?q=" + encodeURIComponent(query)
    + "&types=stoparea&limit=5"
}

function vtBoardUrl(gid, max) {
  return "https://ext-api.vasttrafik.se/pr/v4/stop-areas/" + encodeURIComponent(gid)
    + "/departures?timeSpanInMinutes=120&maxDeparturesPerLineAndDirection=10&limit=" + (max || 30)
}

function parseVtToken(raw) {
  try {
    var data = JSON.parse(String(raw || ""))
    if (!data || !data.access_token) return null
    return {
      token: String(data.access_token),
      expiresMs: (parseInt(data.expires_in, 10) || 3600) * 1000
    }
  } catch (e) {
    return null
  }
}

function parseVtLookup(raw) {
  try {
    var data = JSON.parse(String(raw || ""))
    var list = data.results || []
    var out = []
    for (var i = 0; i < list.length; i++) {
      var s = list[i]
      if (!s || !s.gid || !s.name) continue
      out.push({ extId: String(s.gid), name: String(s.name) })
    }
    return out
  } catch (e) {
    return []
  }
}

function parseVtBoard(raw) {
  try {
    var data = JSON.parse(String(raw || ""))
    var list = data.results || []
    var out = []
    for (var i = 0; i < list.length; i++) {
      var x = list[i]
      var sj = x.serviceJourney || {}
      var line = sj.line || {}
      var schedMs = Date.parse(x.plannedTime || "")
      if (isNaN(schedMs)) continue
      var rtMs = x.estimatedTime ? Date.parse(x.estimatedTime) : NaN
      out.push({
        line: String(line.shortName || line.name || "").trim(),
        cat: String(line.transportMode || "bus"),
        direction: cleanName(sj.direction || sj.directionDetails && sj.directionDetails.fullDirection || ""),
        cancelled: x.isCancelled === true,
        schedMs: schedMs,
        ms: isNaN(rtMs) ? schedMs : rtMs,
        delayMin: isNaN(rtMs) ? 0 : Math.round((rtMs - schedMs) / 60000)
      })
    }
    out.sort(function(a, b) { return a.ms - b.ms })
    return out
  } catch (e) {
    return []
  }
}

function normalizedProvider(value) {
  return String(value || "").trim().toLowerCase() === "vasttrafik" ? "vasttrafik" : "resrobot"
}

if (typeof module !== "undefined") {
  module.exports = {
    lookupUrl: lookupUrl,
    boardUrl: boardUrl,
    parseLookup: parseLookup,
    toMs: toMs,
    cleanName: cleanName,
    glyphFor: glyphFor,
    parseBoard: parseBoard,
    upcoming: upcoming,
    countdownMin: countdownMin,
    countdownText: countdownText,
    clockText: clockText,
    maxShown: maxShown,
    VT_TOKEN_URL: VT_TOKEN_URL,
    vtLookupUrl: vtLookupUrl,
    vtBoardUrl: vtBoardUrl,
    parseVtToken: parseVtToken,
    parseVtLookup: parseVtLookup,
    parseVtBoard: parseVtBoard,
    normalizedProvider: normalizedProvider,
    refreshMinutes: refreshMinutes
  }
}
