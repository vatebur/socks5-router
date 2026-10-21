# Fill a static text template with typed JSON. Credentials are escaped by jq.
. as $state |
($state.inbound.whitelist | length > 0) as $limited |
({type:"field", inboundTag:["socks-in"]} +
    if $limited then {source:$state.inbound.whitelist} else {} end) as $allowed |
$template[0] |
.inbounds[0].listen = $state.inbound.listen |
.inbounds[0].port = $state.inbound.port |
.inbounds[0].settings.accounts = [{user:$state.inbound.username, pass:$state.inbound.password}] |
.outbounds += (if $state.outbound.upstream == null then [] else [{
  tag:"upstream", protocol:"socks", settings:{servers:[{
    address:$state.outbound.upstream.host, port:$state.outbound.upstream.port,
    users:[{user:$state.outbound.upstream.username, pass:$state.outbound.upstream.password}]
  }]}
}] end) |
.routing.rules = (
  (if $state.outbound.mode == "domain" then
     [$allowed + {domain:$state.outbound.domains, outboundTag:"upstream"}]
   else [] end) +
  [$allowed + {outboundTag:(if $state.outbound.mode == "global" then "upstream" else "direct" end)}] +
  (if $limited then [{type:"field", inboundTag:["socks-in"], outboundTag:"blocked"}] else [] end)
) |
.outbounds += (if $limited then [{tag:"blocked", protocol:"blackhole", settings:{}}] else [] end)
| if $state.inbound.enabled then . else .inbounds=[] | .routing.rules=[] end
