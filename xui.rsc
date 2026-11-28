# xui - manage 3x-ui exits on MikroTik (RouterOS 7). v0.1.1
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

  :error ("unknown command; try: \$xui help")
}
