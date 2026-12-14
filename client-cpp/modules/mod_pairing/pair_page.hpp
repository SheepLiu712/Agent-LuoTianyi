#pragma once

namespace agentluo::pairing_detail {
inline constexpr const char* kPairPage = R"HTML(<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width"><title>Device pairing</title><h1>Pair this device</h1>
<form id="pair"><label>Six digit code <input id="code" inputmode="numeric" pattern="[0-9]{6}"
maxlength="6" minlength="6" required autocomplete="off"></label><button>Pair</button></form><pre id="result"></pre>
<script>document.getElementById('pair').onsubmit=async(e)=>{e.preventDefault();
const r=await fetch('/pair',{method:'POST',headers:{'Content-Type':'application/json'},
body:JSON.stringify({code:document.getElementById('code').value})});const p=await r.json();
document.getElementById('code').value='';if(!r.ok){document.getElementById('result').textContent=p.error;return;}
const s=await fetch('/api/status',{headers:{Authorization:'Bearer '+p.token}});
document.getElementById('result').textContent=JSON.stringify(await s.json(),null,2);};</script></html>)HTML";

} // namespace agentluo::pairing_detail
