# xui - manage 3x-ui exits on MikroTik (RouterOS 7). v0.2-dev
# https://github.com/TrafXCloud/mikrotik-xui
# Touches only objects whose comment starts with "xui:".
#
# Install:
#   /tool fetch url="https://raw.githubusercontent.com/TrafXCloud/mikrotik-xui/main/xui.rsc" dst-path=xui.rsc
#   /import file-name=xui.rsc
#   /system scheduler add name=xui-load start-time=startup on-event="/import file-name=xui.rsc"
# Use:
#   $xui help
# (if the console says the variable is unknown: :global xui; $xui help)

:global xui do={
  # ---- router settings ----
  :local wan "ether2"
  :local net "172.17.0.0/24"
  :local prefix "172.17.0."
  :local veth "veth1"
  :local panelIp "172.17.0.2"

  # args typed in the console arrive as num/ip types (9001, 172.17.0.3); keep everything as strings
  :local cmd [:tostr $1]
  :local sub [:tostr $2]
  :local a3 [:tostr $3]
  :local a4 [:tostr $4]
  :local a5 [:tostr $5]

  # "up" = an active route that is not a blackhole (the KILL route is active when the tunnel is down)
  :local isUp do={
    :local all [:len [/ip route find where routing-table=$1 active]]
    :local bh [:len [/ip route find where routing-table=$1 active blackhole]]
    :return ($all > $bh)
  }

  :if ([:len $cmd] = 0 || $cmd = "help") do={
    :put "\$xui list"
    :put "\$xui table add <table> [ip]     (default: first free veth ip)"
    :put "\$xui table del <table>          (refused while ports use it)"
    :put "\$xui port add <port> <table> [tcp|udp|both]   (default tcp)"
    :put "\$xui port move <port> <table>"
    :put "\$xui port del <port>"
    :put "\$xui install                   (checklist only, changes nothing)"
    :return ""
  }

  # ---- read state from xui: comments ----
  # tables: table -> ip   (from mark-connection rules "xui:table=<t>;ip=<ip>")
  :local tables ({})
  :foreach id in=[/ip firewall mangle find where comment~"^xui:table=" action=mark-connection] do={
    :local c [/ip firewall mangle get $id comment]
    :local s [:find $c ";ip="]
    :if ([:typeof $s] = "num") do={
      :set ($tables->[:pick $c 10 $s]) [:pick $c ($s + 4) [:len $c]]
    }
  }
  # ports: port -> table, port -> "/tcp/udp"   (from NAT "xui:port=<p>;table=<t>")
  :local portTable ({})
  :local portProto ({})
  :foreach id in=[/ip firewall nat find where comment~"^xui:port="] do={
    :local c [/ip firewall nat get $id comment]
    :local s [:find $c ";table="]
    :if ([:typeof $s] = "num") do={
      :local p [:pick $c 9 $s]
      :set ($portTable->$p) [:pick $c ($s + 7) [:len $c]]
      :set ($portProto->$p) (($portProto->$p) . "/" . [/ip firewall nat get $id protocol])
    }
  }
  # ips on the veth, without /prefix
  :local vips ({})
  :foreach a in=[/interface veth get [find where name=$veth] address] do={
    :local s [:find $a "/"]
    :if ([:typeof $s] = "num") do={ :set vips ($vips, [:pick $a 0 $s]) } else={ :set vips ($vips, $a) }
  }

  # ---- list ----
  :if ($cmd = "list") do={
    :foreach t,ip in=$tables do={
      :local act "DOWN(dropped)"
      :if ([$isUp $t]) do={ :set act "up" }
      :local pl ""
      :foreach p,pt in=$portTable do={
        :if ($pt = $t) do={ :set pl ($pl . " " . $p . ($portProto->$p)) }
      }
      :local onv false
      :foreach v in=$vips do={ :if ($v = $ip) do={ :set onv true } }
      :local warn ""
      :if (!$onv) do={ :set warn "  WARNING: ip not on $veth" }
      :put ($t . "  " . $ip . "  " . $act . "  ports:" . $pl . $warn)
    }
    :foreach p,pt in=$portTable do={
      :if ([:typeof ($tables->$pt)] = "nothing") do={ :put ("WARNING: port " . $p . " points to unknown table " . $pt) }
    }
    :local free ""
    :foreach v in=$vips do={
      :local used false
      :foreach u in=$tables do={ :if ($u = $v) do={ :set used true } }
      :if (!$used && $v != $panelIp) do={ :set free ($free . " " . $v) }
    }
    :put ("free ips:" . $free)
    :local m "DOWN(dropped)"
    :if ([$isUp "to-mgmt"]) do={ :set m "up" }
    :put ("to-mgmt (panel, dns, unmatched): " . $m)
    :return ""
  }

  # ---- table add ----
  :if ($cmd = "table" && $sub = "add") do={
    :local t $a3
    :local ip $a4
    :if ([:len $t] = 0) do={ :error "usage: \$xui table add <table> [ip]" }
    :local rt [/routing table find where name=$t]
    :if ([:len $rt] = 0) do={ :error ("no routing table named " . $t) }
    :if (![/routing table get ($rt->0) fib]) do={ :error ("table " . $t . " has no fib flag") }
    :if ([:typeof ($tables->$t)] != "nothing") do={ :error ("table " . $t . " already in xui with ip " . ($tables->$t)) }
    :if ([:len $ip] = 0) do={
      :foreach v in=$vips do={
        :if ([:len $ip] = 0 && $v != $panelIp) do={
          :local used false
          :foreach u in=$tables do={ :if ($u = $v) do={ :set used true } }
          :if (!$used) do={ :set ip $v }
        }
      }
      :if ([:len $ip] = 0) do={ :error ("no free ip on " . $veth . "; add one to the veth first") }
    } else={
      :if ($ip = $panelIp) do={ :error ($panelIp . " is only for panel and subscription") }
      :local onv false
      :foreach v in=$vips do={ :if ($v = $ip) do={ :set onv true } }
      :if (!$onv) do={ :error ($ip . " is not on " . $veth) }
      :foreach u,ut in=$tables do={ :if ($ut = $ip) do={ :error ($ip . " already used by table " . $u) } }
    }
    :local before [/ip firewall mangle find where comment="xui:mgmt"]
    :if ([:len $before] != 1) do={ :error "need exactly one mangle rule with comment xui:mgmt" }
    :local cm ("xui:table=" . $t . ";ip=" . $ip)
    :local mark ("xui-" . $t)
    /ip firewall mangle add chain=prerouting src-address=$ip connection-mark=no-mark connection-nat-state=!dstnat dst-address-type=!local action=mark-connection new-connection-mark=$mark passthrough=yes comment=$cm place-before=($before->0)
    /ip firewall mangle add chain=prerouting src-address=$net connection-mark=$mark action=mark-routing new-routing-mark=$t passthrough=no comment=$cm place-before=($before->0)
    /routing rule add src-address=$net routing-mark=$t action=lookup-only-in-table table=$t comment=("xui:table=" . $t)
    :put ("added table " . $t . " -> " . $ip)
    :if (![$isUp $t]) do={ :put "WARNING: table has no route up; its traffic is dropped until one is" }
    :return ""
  }

  # ---- table del ----
  :if ($cmd = "table" && $sub = "del") do={
    :local t $a3
    :if ([:typeof ($tables->$t)] = "nothing") do={ :error ("table " . $t . " is not in xui") }
    :foreach p,pt in=$portTable do={ :if ($pt = $t) do={ :error ("port " . $p . " uses " . $t . "; move or delete it first") } }
    /ip firewall mangle remove [find where comment=("xui:table=" . $t . ";ip=" . ($tables->$t))]
    /routing rule remove [find where comment=("xui:table=" . $t)]
    :put ("deleted table " . $t . "; " . ($tables->$t) . " is free")
    :return ""
  }

  # ---- port add ----
  :if ($cmd = "port" && $sub = "add") do={
    :local port $a3
    :local t $a4
    :local pr $a5
    :if ([:len $pr] = 0) do={ :set pr "tcp" }
    :local protos ({})
    :if ($pr = "tcp" || $pr = "both") do={ :set protos ($protos, "tcp") }
    :if ($pr = "udp" || $pr = "both") do={ :set protos ($protos, "udp") }
    :if ([:len $protos] = 0) do={ :error "protocol must be tcp, udp or both" }
    :if ([:typeof [:tonum $port]] != "num") do={ :error "usage: \$xui port add <port> <table> [tcp|udp|both]" }
    :if ([:typeof ($portTable->$port)] != "nothing") do={ :error ("port " . $port . " already goes to " . ($portTable->$port)) }
    :if ([:typeof ($tables->$t)] = "nothing") do={ :error ("table " . $t . " is not in xui; run: \$xui table add " . $t) }
    :foreach p in=$protos do={
      :if ([:len [/ip firewall nat find where chain=dstnat dst-port=$port protocol=$p]] > 0) do={ :error ("another dstnat rule already uses " . $p . "/" . $port) }
    }
    :foreach p in=$protos do={
      /ip firewall nat add chain=dstnat in-interface=$wan dst-address-type=local protocol=$p dst-port=$port action=dst-nat to-addresses=($tables->$t) comment=("xui:port=" . $port . ";table=" . $t)
    }
    :put ("port " . $port . " -> " . $t . " (" . ($tables->$t) . "). Now create the inbound on " . $port . " in the panel (listen empty, VLESS+Reality).")
    :return ""
  }

  # ---- port move ----
  :if ($cmd = "port" && $sub = "move") do={
    :local port $a3
    :local t $a4
    :if ([:typeof ($portTable->$port)] = "nothing") do={ :error ("port " . $port . " is not in xui") }
    :if ([:typeof ($tables->$t)] = "nothing") do={ :error ("table " . $t . " is not in xui") }
    :foreach id in=[/ip firewall nat find where comment=("xui:port=" . $port . ";table=" . ($portTable->$port))] do={
      /ip firewall nat set $id to-addresses=($tables->$t) comment=("xui:port=" . $port . ";table=" . $t)
    }
    :put ("port " . $port . " moved " . ($portTable->$port) . " -> " . $t . ". Open connections keep the old exit until they reconnect.")
    :return ""
  }

  # ---- port del ----
  :if ($cmd = "port" && $sub = "del") do={
    :local port $a3
    :if ([:typeof ($portTable->$port)] = "nothing") do={ :error ("port " . $port . " is not in xui") }
    /ip firewall nat remove [find where comment=("xui:port=" . $port . ";table=" . ($portTable->$port))]
    :put ("deleted port " . $port . ". Delete its inbound in the panel too.")
    :return ""
  }

  # ---- install (check only; changes nothing) ----
  :if ($cmd = "install") do={
    :if ($sub = "apply") do={ :error "install apply is not written yet. Run \$xui install to see the checklist." }
    :local nAdd 0
    :local nWarn 0
    :put "xui install check (nothing is changed):"

    # RouterOS and container support
    :local ver [/system resource get version]
    :if ([:tonum [:pick $ver 0 [:find $ver "."]]] >= 7) do={ :put ("  OK    RouterOS " . $ver) } else={ :put ("  WARN  RouterOS " . $ver . ": version 7 is needed"); :set nWarn ($nWarn + 1) }
    :if ([:len [/system package find where name="container"]] > 0) do={ :put "  OK    container package" } else={ :put "  WARN  container package is not installed"; :set nWarn ($nWarn + 1) }
    :local dm "unknown"
    :do { :set dm [:tostr [/system device-mode get container]] } on-error={}
    :if ($dm = "true" || $dm = "yes") do={ :put "  OK    device-mode container" } else={ :put ("  WARN  device-mode container is " . $dm . ": run /system device-mode update container=yes and follow the instructions"); :set nWarn ($nWarn + 1) }

    # WAN: interface of the active default route in main
    :local gw ""
    :foreach r in=[/ip route find where dst-address=0.0.0.0/0 routing-table=main active] do={
      :if ([:len $gw] = 0) do={ :set gw [:tostr [/ip route get $r immediate-gw]] }
    }
    :local wanDet ""
    :local pc [:find $gw "%"]
    :if ([:typeof $pc] = "num") do={ :set wanDet [:pick $gw ($pc + 1) [:len $gw]] }
    :if ([:len $wanDet] > 0) do={ :put ("  OK    WAN " . $wanDet . " (default route " . $gw . ")") } else={ :put ("  WARN  no active default route in main; cannot find WAN"); :set nWarn ($nWarn + 1) }

    # bridge with .1
    :local br ""
    :foreach a in=[/ip address find where address=($prefix . "1/24")] do={ :set br [/ip address get $a interface] }
    :if ([:len $br] > 0) do={ :put ("  OK    bridge " . $br . " with " . $prefix . "1/24") } else={ :put ("  ADD   bridge dockers with " . $prefix . "1/24"); :set nAdd ($nAdd + 1) }

    # veth with .2, and how many of .2-.30 it has
    :local vname ""
    :local vcount 0
    :foreach v in=[/interface veth find] do={
      :local has false
      :local cnt 0
      :foreach a in=[/interface veth get $v address] do={
        :local s [:find $a "/"]
        :local aip $a
        :if ([:typeof $s] = "num") do={ :set aip [:pick $a 0 $s] }
        :if ($aip = $panelIp) do={ :set has true }
        :if ([:pick $aip 0 [:len $prefix]] = $prefix) do={ :set cnt ($cnt + 1) }
      }
      :if ($has) do={ :set vname [/interface veth get $v name]; :set vcount $cnt }
    }
    :if ([:len $vname] > 0) do={
      :put ("  OK    veth " . $vname . " with " . $vcount . " ips (" . ($vcount - 1) . " for tables)")
      :if ($vname != $veth) do={ :put ("  WARN  script setting veth=" . $veth . " but the veth with " . $panelIp . " is " . $vname); :set nWarn ($nWarn + 1) }
      :if ([:len $br] > 0) do={
        :if ([:len [/interface bridge port find where interface=$vname bridge=$br]] > 0) do={ :put ("  OK    " . $vname . " is a port of " . $br) } else={ :put ("  WARN  " . $vname . " is not a port of " . $br); :set nWarn ($nWarn + 1) }
      }
    } else={ :put ("  ADD   veth " . $veth . " with " . $prefix . "2-30"); :set nAdd ($nAdd + 1) }

    # container on that veth
    :local ct ""
    :if ([:len $vname] > 0) do={ :set ct [/container find where interface=$vname] }
    :if ([:len $ct] > 0) do={
      :local c ($ct->0)
      :local st "?"
      :do { :if ([/container get $c running]) do={ :set st "running" } else={ :set st "NOT running" } } on-error={ :do { :set st [:tostr [/container get $c status]] } on-error={} }
      :put ("  OK    container " . [/container get $c name] . " (" . $st . ") " . [/container get $c tag] . " root-dir=" . [/container get $c root-dir])
    } else={ :put "  ADD   container 3x-ui from ghcr.io/trafxcloud/3x-ui"; :set nAdd ($nAdd + 1) }

    # to-mgmt table, its routes and rule
    :local mt [/routing table find where name="to-mgmt"]
    :if ([:len $mt] > 0) do={
      :local gws ""
      :foreach r in=[/ip route find where routing-table="to-mgmt"] do={
        :local g [:tostr [/ip route get $r gateway]]
        :if ([:len $g] > 0) do={ :set gws ($gws . " " . $g . "/d" . [/ip route get $r distance]) }
      }
      :put ("  OK    table to-mgmt, routes:" . $gws)
      :if ([:len $gws] = 0) do={ :put "  INFO  to-mgmt has no routes yet; table add will add them"; }
    } else={ :put "  ADD   table to-mgmt"; :set nAdd ($nAdd + 1) }
    :if ([:len [/routing rule find where comment="xui:mgmt"]] > 0) do={ :put "  OK    routing rule xui:mgmt" } else={ :put "  ADD   routing rule xui:mgmt"; :set nAdd ($nAdd + 1) }

    # mangle: xui:mgmt and xui:mgmt-route must come after every xui:table= rule
    :local i 0
    :local iM -1
    :local iR -1
    :local iT -1
    :foreach r in=[/ip firewall mangle find where chain=prerouting] do={
      :local c [:tostr [/ip firewall mangle get $r comment]]
      :if ($c = "xui:mgmt") do={ :set iM $i }
      :if ($c = "xui:mgmt-route") do={ :set iR $i }
      :if ([:pick $c 0 10] = "xui:table=") do={ :set iT $i }
      :set i ($i + 1)
    }
    :if ($iM < 0) do={ :put "  ADD   mangle xui:mgmt"; :set nAdd ($nAdd + 1) }
    :if ($iR < 0) do={ :put "  ADD   mangle xui:mgmt-route"; :set nAdd ($nAdd + 1) }
    :if ($iM >= 0 && $iR >= 0) do={
      :if ($iM > $iT && $iR > $iM) do={ :put "  OK    mangle xui:mgmt and xui:mgmt-route, after all table rules" } else={ :put ("  WARN  mangle order wrong: last table rule #" . $iT . ", xui:mgmt #" . $iM . ", xui:mgmt-route #" . $iR); :set nWarn ($nWarn + 1) }
    }
    :foreach c in={"xui:mss-clients";"xui:mss-tunnels"} do={
      :if ([:len [/ip firewall mangle find where comment=$c]] > 0) do={ :put ("  OK    mangle " . $c) } else={ :put ("  ADD   mangle " . $c); :set nAdd ($nAdd + 1) }
    }

    # nat
    :local keep [/ip firewall nat find where comment="xui:keep-client-ip"]
    :local sn [/ip firewall nat find where chain=srcnat]
    :if ([:len $keep] = 0) do={ :put "  ADD   nat xui:keep-client-ip (first srcnat rule)"; :set nAdd ($nAdd + 1) } else={
      :if (($sn->0) = ($keep->0)) do={ :put "  OK    nat xui:keep-client-ip is the first srcnat rule" } else={ :put "  WARN  nat xui:keep-client-ip is not the first srcnat rule"; :set nWarn ($nWarn + 1) }
    }
    :if ([:len [/ip firewall nat find where comment="xui:masquerade"]] > 0) do={ :put "  OK    nat xui:masquerade" } else={ :put "  ADD   nat xui:masquerade"; :set nAdd ($nAdd + 1) }
    :foreach c in={"xui:panel";"xui:sub"} do={
      :local n [/ip firewall nat find where comment=$c]
      :if ([:len $n] > 0) do={
        :local r ($n->0)
        :put ("  OK    nat " . $c . ": " . [/ip firewall nat get $r in-interface] . ":" . [/ip firewall nat get $r dst-port] . " -> " . [/ip firewall nat get $r to-addresses] . ":" . [/ip firewall nat get $r to-ports])
        :if ([:len $wanDet] > 0 && [/ip firewall nat get $r in-interface] != $wanDet) do={ :put ("  WARN  " . $c . " in-interface is not the detected WAN " . $wanDet); :set nWarn ($nWarn + 1) }
      } else={ :put ("  ADD   nat " . $c); :set nAdd ($nAdd + 1) }
    }

    # filter
    :local fi [/ip firewall filter find where comment~"^xui:input"]
    :if ([:len $fi] > 0) do={
      :local hasDrop false
      :foreach r in=$fi do={ :if ([/ip firewall filter get $r action] = "drop") do={ :set hasDrop true } }
      :if ($hasDrop) do={ :put ("  OK    filter xui:input (" . [:len $fi] . " rules)") } else={ :put "  WARN  filter xui:input has no drop rule"; :set nWarn ($nWarn + 1) }
    } else={ :put "  ADD   filter xui:input"; :set nAdd ($nAdd + 1) }
    :if ([:len [/ip firewall filter find where action=fasttrack-connection !disabled]] > 0) do={
      :if ([:len [/ip firewall filter find where comment="xui:no-fasttrack"]] > 0) do={ :put "  OK    filter xui:no-fasttrack (fasttrack rule exists)" } else={ :put "  ADD   filter xui:no-fasttrack above the fasttrack rule"; :set nAdd ($nAdd + 1) }
    } else={ :put "  OK    no fasttrack rule" }

    :put ("result: " . $nAdd . " to add, " . $nWarn . " warnings. Nothing was changed.")
    :return ""
  }

  :error ("unknown command; try: \$xui help")
}
