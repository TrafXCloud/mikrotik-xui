# xui - manage 3x-ui exits on MikroTik (RouterOS 7). v1.0
# https://github.com/TrafXCloud/mikrotik-xui
# Touches only objects whose comment starts with "xui:".
#
# Install:
#   /tool fetch url="https://raw.githubusercontent.com/TrafXCloud/mikrotik-xui/main/xui.rsc" dst-path=xui.rsc
#   /import file-name=xui.rsc
#   /system scheduler add name=xui-load start-time=startup on-event="/import file-name=xui.rsc"
# Use:
#   $xui help
# In the terminal start every line with ":global xui;" (without it $xui silently does nothing):
#   :global xui; $xui help

:global xui do={
  # ---- router settings ----
  # The container network is found below ("network"): the one xui already has on this router, else for a
  # new install the first free 172.31.N.0/24. .1 is the router, .2 the panel, .3-.30 the tables, .31 Caddy.
  # used only by "install apply" when it has to create things
  :local newVeth "veth-xui"
  :local bridge "br-xui"
  :local lastIp 30
  :local ctName "3x-ui"
  :local image "ghcr.io/trafxcloud/3x-ui:3.11.0"
  # public port on the WAN -> port inside the container
  :local panelPub "1422"
  :local panelIn "2053"
  :local subPub "1423"
  :local subIn "2096"
  # "tls apply": Caddy in front of the panel with a Let's Encrypt certificate (.31 is outside .2-lastIp)
  :local caddyVeth "veth-caddy"
  :local caddyName "xui-caddy"
  :local caddyImage "ghcr.io/trafxcloud/caddy:2.11.9"
  # install downloads xui-init.sh and xray-template.json from here
  :local repo "https://raw.githubusercontent.com/TrafXCloud/mikrotik-xui/main"

  # args typed in the console arrive as num/ip types (9001, 172.31.0.3); keep everything as strings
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
  # gateway of a table's default route (not a blackhole, lowest distance); "" if none
  :local tableGw do={
    :local g ""
    :local gd 1000
    :foreach r in=[/ip route find where routing-table=$1 dst-address=0.0.0.0/0 !blackhole] do={
      :local d [/ip route get $r distance]
      :local rg [:tostr [/ip route get $r gateway]]
      :if ([:len $rg] > 0 && $d < $gd) do={ :set gd $d; :set g $rg }
    }
    :return $g
  }
  # true if to-mgmt already has a route (not a blackhole) via this gateway
  :local mgmtHas do={
    :local have false
    :foreach r in=[/ip route find where routing-table="to-mgmt" !blackhole] do={
      :if ([:tostr [/ip route get $r gateway]] = $1) do={ :set have true }
    }
    :return $have
  }
  # run a command built at run time; commands whose syntax differs between versions go
  # through this, so an unknown parameter does not break /import of the whole file
  :local run do={
    :local ok true
    :do { :local f [:parse $1]; $f } on-error={ :set ok false }
    :return $ok
  }
  # older versions have a status string instead of the running flag
  :local ctRunning do={
    :local r false
    :do { :set r [/container get $1 running] } on-error={
      :do { :local st [:tostr [/container get $1 status]]; :set r ($st = "running" || $st = "stopping") } on-error={}
    }
    :return $r
  }

  :if ([:len $cmd] = 0 || $cmd = "help") do={
    :put "\$xui list"
    :put "\$xui table add <table> [ip]     (default: first free veth ip; also adds the table's gateway to to-mgmt)"
    :put "\$xui table del <table>          (refused while ports use it)"
    :put "\$xui table sync [table]        (after changing a tunnel or table route; clears that table's old connections)"
    :put "\$xui port add <port> <table> [tcp|udp|both]   (default tcp)"
    :put "\$xui port move <port> <table>"
    :put "\$xui port del <port>"
    :put "\$xui install                   (checklist only, changes nothing)"
    :put "\$xui install apply [password] (creates only the ADD items; panel user trafx, random password if none)"
    :put "\$xui tls                       (panel https status)"
    :put "\$xui tls apply                 (trusted Let's Encrypt https for panel and subscription, via Caddy; needs port 80)"
    :put "\$xui tls apply <domain>        (the same for a domain whose A record is the router ip, e.g. panel.example.com)"
    :put "\$xui tls apply self            (self-signed https for the panel, no port 80 needed)"
    :put "\$xui tls off                   (plain http again)"
    :put "\$xui uninstall                 (lists what would be removed, changes nothing)"
    :put "\$xui uninstall apply           (removes everything xui made; panel data is kept)"
    :return ""
  }

  # without the container package /interface veth and /container do not exist: every command below would
  # stop with "bad command name"
  :if ([:len [/system package find where name="container"]] = 0) do={
    :local v [/system resource get version]
    :if ([:typeof [:find $v " "]] = "num") do={ :set v [:pick $v 0 [:find $v " "]] }
    :local ar [/system resource get architecture-name]
    :local sfx ""
    :if ($ar != "x86_64" && $ar != "x86") do={ :set sfx ("-" . $ar) }
    :put "the container package is not installed. Get it (same version as RouterOS), then reboot:"
    :put ("  /tool fetch url=\"https://download.mikrotik.com/routeros/" . $v . "/container-" . $v . $sfx . ".npk\"")
    :put "  /system reboot"
    :put "then turn containers on (it asks for a power cycle or the reset button within 5 minutes):"
    :put "  /system device-mode update container=yes"
    :return ""
  }

  # ---- network ----
  # "172.31.4.2/24" -> "172.31.4."
  :local prefixOf do={
    :local a [:tostr $1]
    :local d -1
    :if ([:len $a] > 0) do={ :for i from=0 to=([:len $a] - 1) do={ :if ([:pick $a $i] = ".") do={ :set d $i } } }
    :if ($d < 0) do={ :return "" }
    :return [:pick $a 0 ($d + 1)]
  }
  # what xui made before, also when an install or uninstall stopped half way
  :local prefix ""
  :foreach id in=[/ip firewall nat find where comment="xui:panel"] do={ :set prefix [$prefixOf [/ip firewall nat get $id to-addresses]] }
  :if ([:len $prefix] = 0) do={ :foreach id in=[/interface veth find where comment="xui:veth"] do={ :set prefix [$prefixOf ([/interface veth get $id address]->0)] } }
  :if ([:len $prefix] = 0) do={ :foreach id in=[/ip address find where comment="xui:bridge"] do={ :set prefix [$prefixOf [/ip address get $id address]] } }
  # a 3x-ui container made by hand on the network xui used before (172.17.0.2): xui goes on with it
  :if ([:len $prefix] = 0) do={
    :foreach id in=[/interface veth find] do={
      :local on false
      :foreach a in=[/interface veth get $id address] do={ :if ([:pick [:tostr $a] 0 11] = "172.17.0.2/") do={ :set on true } }
      :if ($on) do={
        :local vn [/interface veth get $id name]
        :foreach c in=[/container find where interface=$vn] do={
          :local what ""
          :do { :set what ($what . [:tostr [/container get $c name]]) } on-error={}
          :do { :set what ($what . [:tostr [/container get $c tag]]) } on-error={}
          :if ([:typeof [:find $what "3x-ui"]] = "num") do={ :set prefix "172.17.0." }
        }
      }
    }
  }
  # new: no address, route or veth of the router may touch it
  :if ([:len $prefix] = 0) do={
    :local n 0
    :while ([:len $prefix] = 0 && $n < 256) do={
      :local cand ("172.31." . $n . ".")
      :local cn [:toip ($cand . "0")]
      :local cm [:toip ($cand . "255")]
      :local free true
      :foreach r in=[/ip route find where dst-address!=0.0.0.0/0] do={
        :if ($free) do={
          :local d [/ip route get $r dst-address]
          :local ds [:tostr $d]
          :local sl [:find $ds "/"]
          :local di $ds
          :if ([:typeof $sl] = "num") do={ :set di [:pick $ds 0 $sl] }
          :set di [:toip $di]
          :if ([:typeof $di] = "ip") do={
            :if ($di >= $cn && $di <= $cm) do={ :set free false }
            :if ([:typeof $sl] = "num" && $cn in $d) do={ :set free false }
          }
        }
      }
      :foreach a in=[/ip address find] do={ :if ([$prefixOf [/ip address get $a address]] = $cand) do={ :set free false } }
      :foreach v in=[/interface veth find] do={
        :foreach a in=[/interface veth get $v address] do={ :if ([$prefixOf $a] = $cand) do={ :set free false } }
      }
      :if ($free) do={ :set prefix $cand }
      :set n ($n + 1)
    }
    :if ([:len $prefix] = 0) do={ :error "no free 172.31.N.0/24 on this router for the container (see /ip route print where dst-address in 172.16.0.0/12)" }
  }
  :local net ($prefix . "0/24")
  :local panelIp ($prefix . "2")
  :local caddyIp ($prefix . "31")
  # the veth that has the panel's ip
  :local veth $newVeth
  :foreach id in=[/interface veth find] do={
    :foreach a in=[/interface veth get $id address] do={ :if ([:tostr $a] = ($panelIp . "/24") || [:tostr $a] = $panelIp) do={ :set veth [/interface veth get $id name] } }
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
  # (no veth yet on a fresh router: then vips stays empty)
  :foreach vi in=[/interface veth find where name=$veth] do={
    :foreach a in=[/interface veth get $vi address] do={
      :local s [:find $a "/"]
      :if ([:typeof $s] = "num") do={ :set vips ($vips, [:pick $a 0 $s]) } else={ :set vips ($vips, $a) }
    }
  }
  # WAN = in-interface of the xui:panel rule (install creates it on the detected WAN)
  :local wan ""
  :foreach id in=[/ip firewall nat find where comment="xui:panel"] do={ :set wan [:tostr [/ip firewall nat get $id in-interface]] }
  # public ports: the ones the router already uses win over the settings above (the settings come
  # back to their defaults with every update of this file)
  :foreach c in={"xui:panel";"xui:sub"} do={
    :foreach id in=[/ip firewall nat find where comment=$c] do={
      :local dp [:tostr [/ip firewall nat get $id dst-port]]
      :if ([:len $dp] > 0 && [:typeof [:tonum $dp]] = "num") do={
        :if ($c = "xui:panel") do={ :set panelPub $dp } else={ :set subPub $dp }
      }
    }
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
    :local gws ""
    :foreach r in=[/ip route find where routing-table="to-mgmt" !blackhole] do={
      :set gws ($gws . " " . [:tostr [/ip route get $r gateway]] . "/d" . [/ip route get $r distance])
    }
    :put ("to-mgmt (panel, dns, unmatched): " . $m . "  via:" . $gws)
    :local pm "straight to 3x-ui (http, or self-signed https; see \$xui tls)"
    :foreach r in=[/ip firewall nat find where comment="xui:panel"] do={ :if ([:tostr [/ip firewall nat get $r to-addresses]] = $caddyIp) do={ :set pm "https, Let's Encrypt via Caddy" } }
    :put ("panel: " . $pm)
    # the to-mgmt copies are fixed gateways: they do not follow a later change of the table's route
    :local stale false
    # to-mgmt routes made by hand (no "xui:mgmt=<table>" comment): the admin chose them; no warning for missing tables
    :local manual false
    :foreach r in=[/ip route find where routing-table="to-mgmt" !blackhole] do={
      :if ([:pick [:tostr [/ip route get $r comment]] 0 9] != "xui:mgmt=") do={ :set manual true }
    }
    :foreach t,ip in=$tables do={
      :local cur [$tableGw $t]
      :local mine [/ip route find where routing-table="to-mgmt" comment=("xui:mgmt=" . $t)]
      :if ([:len $mine] > 0) do={
        :local g [:tostr [/ip route get ($mine->0) gateway]]
        :if ([:len $cur] > 0 && $cur != $g) do={ :put ("WARNING: to-mgmt has " . $g . " for " . $t . ", but " . $t . " now goes via " . $cur); :set stale true }
      } else={
        :if (!$manual && [:len $cur] > 0 && ![$mgmtHas $cur]) do={ :put ("WARNING: to-mgmt has no route via " . $t . " (" . $cur . ")"); :set stale true }
      }
    }
    :if ($stale) do={ :put "fix: :global xui; \$xui table sync" }
    :return ""
  }

  # ---- table sync ----
  # after a tunnel or a table route was changed: make the to-mgmt copies match the tables again,
  # and clear the open connections of a table whose gateway changed (masquerade keeps the source
  # address a connection started with, so those connections would leave with the old tunnel's ip).
  # "table sync <table>" also clears that table's connections (a changed route that to-mgmt has no copy of).
  :if ($cmd = "table" && $sub = "sync") do={
    :if ([:len [/routing table find where name="to-mgmt"]] = 0) do={ :error "no to-mgmt table; run \$xui install" }
    :if ([:len $a3] > 0 && [:typeof ($tables->$a3)] = "nothing") do={ :error ("table " . $a3 . " is not in xui") }
    :local n 0
    :local manual false
    :foreach r in=[/ip route find where routing-table="to-mgmt" !blackhole] do={
      :if ([:pick [:tostr [/ip route get $r comment]] 0 9] != "xui:mgmt=") do={ :set manual true }
    }
    :if ($manual) do={ :put "to-mgmt has routes made by hand: only the routes xui added are synced, none are added" }
    :foreach t,ip in=$tables do={
      :local cur [$tableGw $t]
      :local clear ($t = $a3)
      :local mine [/ip route find where routing-table="to-mgmt" comment=("xui:mgmt=" . $t)]
      :if ([:len $mine] > 0) do={
        :local g [:tostr [/ip route get ($mine->0) gateway]]
        :if ([:len $cur] > 0 && $cur != $g) do={
          /ip route set ($mine->0) gateway=$cur
          :put ("to-mgmt: " . $t . " now via " . $cur . " (was " . $g . ")")
          :set clear true
          :set n ($n + 1)
        }
      } else={
        :if (!$manual && [:len $cur] > 0 && ![$mgmtHas $cur]) do={
          :local maxd 0
          :foreach r in=[/ip route find where routing-table="to-mgmt" !blackhole] do={
            :local d [/ip route get $r distance]
            :if ($d > $maxd) do={ :set maxd $d }
          }
          /ip route add dst-address=0.0.0.0/0 gateway=$cur routing-table=to-mgmt distance=($maxd + 1) comment=("xui:mgmt=" . $t)
          :put ("to-mgmt: added " . $cur . " for " . $t . " with distance " . ($maxd + 1))
          :set n ($n + 1)
        }
      }
      :if ($clear) do={
        # "ip:port" on older versions, the ip alone on newer ones (the port is in src-port)
        :local cs [/ip firewall connection find where src-address~("^" . $ip . "(:|\$)")]
        :do { /ip firewall connection remove $cs } on-error={}
        :put ("  cleared " . [:len $cs] . " open connections of " . $t . " (" . $ip . "); its users reconnect on their own")
      }
    }
    :if ($n = 0 && [:len $a3] = 0) do={ :put "to-mgmt matches the tables; nothing to change." }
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
    :if ($t = "to-mgmt") do={ :error "to-mgmt belongs to xui; add the tunnel tables instead" }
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
    :if ([:len $before] != 1) do={ :error "need exactly one mangle rule with comment xui:mgmt; run \$xui install" }
    :local cm ("xui:table=" . $t . ";ip=" . $ip)
    :local mark ("xui-" . $t)
    /ip firewall mangle add chain=prerouting src-address=$ip connection-mark=no-mark connection-nat-state=!dstnat dst-address-type=!local action=mark-connection new-connection-mark=$mark passthrough=yes comment=$cm place-before=($before->0)
    /ip firewall mangle add chain=prerouting src-address=$net connection-mark=$mark action=mark-routing new-routing-mark=$t passthrough=no comment=$cm place-before=($before->0)
    /routing rule add src-address=$net routing-mark=$t action=lookup-only-in-table table=$t comment=("xui:table=" . $t)
    :put ("added table " . $t . " -> " . $ip)
    :if (![$isUp $t]) do={ :put "WARNING: table has no route up; its traffic is dropped until one is" }

    # to-mgmt: the table's default gateway becomes the next backup, unless to-mgmt already has it
    :if ([:len [/routing table find where name="to-mgmt"]] = 0) do={
      :put "WARNING: no to-mgmt table; run \$xui install"
    } else={
      :local g [$tableGw $t]
      :if ([:len $g] = 0) do={
        :put ("to-mgmt: " . $t . " has no default route with a gateway; to-mgmt not changed")
      } else={
        :local have false
        :local maxd 0
        :foreach r in=[/ip route find where routing-table="to-mgmt" !blackhole] do={
          :if ([:tostr [/ip route get $r gateway]] = $g) do={ :set have true }
          :local d [/ip route get $r distance]
          :if ($d > $maxd) do={ :set maxd $d }
        }
        :if ($have) do={
          :put ("to-mgmt already goes via " . $g)
        } else={
          /ip route add dst-address=0.0.0.0/0 gateway=$g routing-table=to-mgmt distance=($maxd + 1) comment=("xui:mgmt=" . $t)
          :put ("to-mgmt: added " . $g . " with distance " . ($maxd + 1) . " (panel, dns and unmatched traffic use the lowest distance that is up)")
        }
      }
    }
    :put ("next: :global xui; \$xui port add <port> " . $t)
    :return ""
  }

  # ---- table del ----
  :if ($cmd = "table" && $sub = "del") do={
    :local t $a3
    :if ([:typeof ($tables->$t)] = "nothing") do={ :error ("table " . $t . " is not in xui") }
    :foreach p,pt in=$portTable do={ :if ($pt = $t) do={ :error ("port " . $p . " uses " . $t . "; move or delete it first") } }
    /ip firewall mangle remove [find where comment=("xui:table=" . $t . ";ip=" . ($tables->$t))]
    /routing rule remove [find where comment=("xui:table=" . $t)]
    /ip route remove [find where routing-table="to-mgmt" comment=("xui:mgmt=" . $t)]
    :put ("deleted table " . $t . "; " . ($tables->$t) . " is free")
    :if ([:len [/ip route find where routing-table="to-mgmt" !blackhole]] = 0) do={ :put "WARNING: to-mgmt has no route now; panel dns and unmatched traffic are dropped until you add a table" }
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
    :if ([:len $wan] = 0) do={ :error "no WAN: nat rule xui:panel is missing or has no in-interface; run \$xui install" }
    :if ([:typeof ($portTable->$port)] != "nothing") do={ :error ("port " . $port . " already goes to " . ($portTable->$port)) }
    :if ([:typeof ($tables->$t)] = "nothing") do={ :error ("table " . $t . " is not in xui; run: \$xui table add " . $t) }
    # not $port: inside "find where" that is the rule's own port property
    :local want $port
    :foreach p in=$protos do={
      :if ([:len [/ip firewall nat find where chain=dstnat dst-port=$want protocol=$p]] > 0) do={ :error ("another dstnat rule already uses " . $p . "/" . $port) }
    }
    :foreach p in=$protos do={
      /ip firewall nat add chain=dstnat in-interface=$wan dst-address-type=local protocol=$p dst-port=$port action=dst-nat to-addresses=($tables->$t) comment=("xui:port=" . $port . ";table=" . $t)
    }
    :put ("port " . $port . " -> " . $t . " (" . ($tables->$t) . ") on " . $wan . ". Now create the inbound on " . $port . " in the panel (listen empty, VLESS+Reality).")
    :return ""
  }

  # ---- port move ----
  :if ($cmd = "port" && $sub = "move") do={
    :local port $a3
    :local t $a4
    :if ([:typeof ($portTable->$port)] = "nothing") do={ :error ("port " . $port . " is not in xui") }
    :if ([:typeof ($tables->$t)] = "nothing") do={ :error ("table " . $t . " is not in xui") }
    # made before "find where": in there $port is the rule's own port property
    :local cm ("xui:port=" . $port . ";table=" . ($portTable->$port))
    :foreach id in=[/ip firewall nat find where comment=$cm] do={
      /ip firewall nat set $id to-addresses=($tables->$t) comment=("xui:port=" . $port . ";table=" . $t)
    }
    :put ("port " . $port . " moved " . ($portTable->$port) . " -> " . $t . ". Open connections keep the old exit until they reconnect.")
    :return ""
  }

  # ---- port del ----
  :if ($cmd = "port" && $sub = "del") do={
    :local port $a3
    :if ([:typeof ($portTable->$port)] = "nothing") do={ :error ("port " . $port . " is not in xui") }
    # made before "find where": in there $port is the rule's own port property
    :local cm ("xui:port=" . $port . ";table=" . ($portTable->$port))
    /ip firewall nat remove [find where comment=$cm]
    :put ("deleted port " . $port . ". Delete its inbound in the panel too.")
    :return ""
  }

  # ---- install ----
  # pass "check": print the checklist. "install apply" then runs pass "apply",
  # which creates only the ADD items, and only if the check had no warnings.
  :if ($cmd = "install") do={
    :if ([:len $sub] > 0 && $sub != "apply") do={ :error "usage: \$xui install [apply [password]]" }
    # print only in the check pass
    :local out do={ :if ($1 != "apply") do={ :put $2 } }
    # panel login for a fresh container: user trafx, password from the command line or a short random one
    :local pw $a3
    :if ([:len $pw] > 0) do={
      :local pwOk "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-@!#%+=:,"
      :if ([:len $pw] < 6) do={ :error "password: at least 6 characters" }
      :for i from=0 to=([:len $pw] - 1) do={
        :if ([:typeof [:find $pwOk [:pick $pw $i]]] != "num") do={ :error "password: use only letters, digits and . _ - @ ! # % + = : ," }
      }
    } else={
      # no look-alike characters (l 1 o 0 i)
      :local al "abcdefghjkmnpqrstuvwxyz23456789"
      :for i from=1 to=8 do={ :set pw ($pw . [:pick $al [:rndnum from=0 to=([:len $al] - 1)]]) }
    }
    # what to say about the login at the end: "set", "log" (3x-ui made one), "kept" (old data), "" (container existed)
    :local login ""

    :foreach pass in={"check";"apply"} do={
      :local nAdd 0
      :local nWarn 0
      :if ($pass = "check") do={ :put "xui install check:" } else={ :put "xui install apply:" }

      # RouterOS and container support
      :local ver [/system resource get version]
      :if ([:tonum [:pick $ver 0 [:find $ver "."]]] >= 7) do={ $out $pass ("  OK    RouterOS " . $ver) } else={ :put ("  WARN  RouterOS " . $ver . ": version 7 is needed"); :set nWarn ($nWarn + 1) }
      :if ([:len [/system package find where name="container"]] > 0) do={ $out $pass "  OK    container package" } else={ :put "  WARN  container package is not installed"; :set nWarn ($nWarn + 1) }
      :local dm "unknown"
      :do { :set dm [:tostr [/system device-mode get container]] } on-error={}
      :if ($dm = "true" || $dm = "yes") do={ $out $pass "  OK    device-mode container" } else={ :put ("  WARN  device-mode container is " . $dm . ": run /system device-mode update container=yes and follow the instructions"); :set nWarn ($nWarn + 1) }

      # WAN: interface of the active default route in main
      :local gw ""
      :foreach r in=[/ip route find where dst-address=0.0.0.0/0 routing-table=main active] do={
        :if ([:len $gw] = 0) do={ :set gw [:tostr [/ip route get $r immediate-gw]] }
      }
      :local wanDet ""
      :local pc [:find $gw "%"]
      :if ([:typeof $pc] = "num") do={
        :set wanDet [:pick $gw ($pc + 1) [:len $gw]]
      } else={
        # pppoe and other p2p links: immediate-gw is the interface itself
        :if ([:len $gw] > 0 && [:len [/interface find where name=$gw]] > 0) do={ :set wanDet $gw }
      }
      :if ([:len $wanDet] > 0) do={ $out $pass ("  OK    WAN " . $wanDet . " (default route " . $gw . ")") } else={ :put ("  WARN  no active default route in main; cannot find WAN"); :set nWarn ($nWarn + 1) }

      # bridge with .1
      :local br ""
      :foreach a in=[/ip address find where address=($prefix . "1/24")] do={ :set br [/ip address get $a interface] }
      :if ([:len $br] > 0) do={
        $out $pass ("  OK    bridge " . $br . " with " . $prefix . "1/24")
      } else={
        :local clash ""
        :foreach a in=[/ip address find] do={
          :local ad [:tostr [/ip address get $a address]]
          :if ([:pick $ad 0 [:len $prefix]] = $prefix) do={ :set clash ($ad . " on " . [/ip address get $a interface]) }
        }
        :if ([:len $clash] > 0) do={
          :put ("  WARN  " . $clash . " is inside " . $net . "; xui needs " . $prefix . "1/24 on its bridge"); :set nWarn ($nWarn + 1)
        } else={
          :if ($pass = "apply") do={
            :if ([:len [/interface bridge find where name=$bridge]] = 0) do={ /interface bridge add name=$bridge comment="xui:bridge" }
            /ip address add address=($prefix . "1/24") interface=$bridge comment="xui:bridge"
            :set br $bridge
            :put ("  DONE  bridge " . $bridge . " with " . $prefix . "1/24")
          } else={ :put ("  ADD   bridge " . $bridge . " with " . $prefix . "1/24"); :set nAdd ($nAdd + 1) }
        }
      }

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
        $out $pass ("  OK    veth " . $vname . " with " . $vcount . " ips (" . ($vcount - 1) . " for tables)")
        :if ($vname != $veth) do={ :put ("  WARN  script setting veth=" . $veth . " but the veth with " . $panelIp . " is " . $vname); :set nWarn ($nWarn + 1) }
        :if ([:len $br] > 0) do={
          :if ([:len [/interface bridge port find where interface=$vname bridge=$br]] > 0) do={ $out $pass ("  OK    " . $vname . " is a port of " . $br) } else={ :put ("  WARN  " . $vname . " is not a port of " . $br); :set nWarn ($nWarn + 1) }
        }
      } else={
        :if ([:len [/interface veth find where name=$veth]] > 0) do={
          :put ("  WARN  veth " . $veth . " exists but does not have " . $panelIp); :set nWarn ($nWarn + 1)
        } else={
          :if ($pass = "apply") do={
            :local addrs ""
            :for i from=2 to=$lastIp do={
              :if ([:len $addrs] > 0) do={ :set addrs ($addrs . ",") }
              :set addrs ($addrs . $prefix . $i . "/24")
            }
            /interface veth add name=$veth address=$addrs gateway=($prefix . "1") comment="xui:veth"
            /interface bridge port add bridge=$br interface=$veth comment="xui:veth"
            :set vname $veth
            :set vcount ($lastIp - 1)
            :put ("  DONE  veth " . $veth . " with " . $prefix . "2-" . $lastIp . ", port of " . $br)
          } else={ :put ("  ADD   veth " . $veth . " with " . $prefix . "2-" . $lastIp); :set nAdd ($nAdd + 1) }
        }
      }

      # container on that veth
      :local ct ""
      :if ([:len $vname] > 0) do={ :set ct [/container find where interface=$vname] }
      :if ([:len $ct] > 0) do={
        :local c ($ct->0)
        :local st "?"
        :do { :if ([/container get $c running]) do={ :set st "running" } else={ :set st "NOT running" } } on-error={ :do { :set st [:tostr [/container get $c status]] } on-error={} }
        $out $pass ("  OK    container " . [/container get $c name] . " (" . $st . ") " . [/container get $c tag] . " root-dir=" . [/container get $c root-dir])
      } else={
        # where to put it: next to an existing container, else on the first disk, else internal storage
        :local base ""
        :foreach c in=[/container find] do={
          :local rd [:tostr [/container get $c root-dir]]
          :if ([:len $base] = 0 && [:len $rd] > 0) do={
            :local ls -1
            :for i from=0 to=([:len $rd] - 1) do={ :if ([:pick $rd $i] = "/") do={ :set ls $i } }
            :if ($ls > 0) do={ :set base [:pick $rd 0 $ls] }
          }
        }
        :local internal false
        :if ([:len $base] = 0) do={
          # only a mounted, writable ext4/btrfs disk (not a cd-rom, iso or fat usb stick)
          :foreach d in=[/disk find] do={
            :local mp ""
            :local fs ""
            :local ro ""
            :do { :set mp [:tostr [/disk get $d mount-point]] } on-error={}
            :do { :set fs [:tostr [/disk get $d fs]] } on-error={}
            :do { :set ro [:tostr [/disk get $d mount-read-only]] } on-error={}
            :if ([:len $base] = 0 && [:len $mp] > 0 && ($fs = "ext4" || $fs = "btrfs") && $ro != "true" && $ro != "yes") do={ :set base ($mp . "/containers") }
          }
        }
        :if ([:len $base] = 0) do={ :set base "containers"; :set internal true }
        :local rootDir ($base . "/" . $ctName)
        :local dataDir ($base . "/" . $ctName . "-data")
        :local freeMb ([/system resource get free-hdd-space] / 1048576)
        # fresh = no panel database yet; then login and template are set on the first start
        :local fresh ([:len [/file find where name=($dataDir . "/x-ui.db")]] = 0 && [:len [/file find where name=("/" . $dataDir . "/x-ui.db")]] = 0)
        :if ([:len [/container find where name=$ctName]] > 0) do={
          :put ("  WARN  a container named " . $ctName . " exists but is not on " . $veth); :set nWarn ($nWarn + 1)
        } else={
          :if ($internal && $freeMb < 200) do={
            :put ("  WARN  no disk and only " . $freeMb . " MB free on internal storage; connect a USB/SD disk for the container"); :set nWarn ($nWarn + 1)
          } else={
            :if ($pass = "apply") do={
              :local tz [:tostr [/system clock get time-zone-name]]
              # lists left by an earlier install that stopped half way (no container uses them: it does not exist)
              :foreach m in={"envs";"mounts"} do={
                :foreach q in={"list";"name"} do={ [$run ("/container " . $m . " remove [find where " . $q . "=xui]")] }
              }
              # RouterOS 7.20+ names env/mount lists with list=, older versions with name=
              :if (![$run ("/container envs add list=xui key=TZ value=\"" . $tz . "\"")]) do={ [$run ("/container envs add name=xui key=TZ value=\"" . $tz . "\"")] }
              :if (![$run ("/container mounts add list=xui src=\"" . $dataDir . "\" dst=/etc/x-ui")]) do={ [$run ("/container mounts add name=xui src=\"" . $dataDir . "\" dst=/etc/x-ui")] }
              # fresh: put xui-init.sh, the xray template (both from GitHub) and the login in the data folder.
              # The router downloads them: the container has no internet until "table add".
              :local init false
              :if ($fresh) do={
                :set login "log"
                :local ok true
                :foreach f in={"xui-init.sh";"xray-template.json"} do={
                  :do { :local r [/tool fetch url=($repo . "/" . $f) dst-path=($dataDir . "/" . $f) as-value] } on-error={ :set ok false }
                  :delay 1s
                  :if ([:len [/file find where name=($dataDir . "/" . $f)]] = 0) do={ :set ok false }
                }
                :if ($ok) do={
                  :set ok [$run ("/file add name=\"" . $dataDir . "/xui-init.env\" contents=\"XUI_USER=\\\"trafx\\\"\\nXUI_PASS=\\\"" . $pw . "\\\"\\n\"")]
                }
                # the panel builds subscription links from the port inside (2096) unless told the public one
                :local fip ""
                :foreach a in=[/ip address find where interface=$wanDet] do={
                  :if ([:len $fip] = 0) do={ :local ad [:tostr [/ip address get $a address]]; :set fip [:pick $ad 0 [:find $ad "/"]] }
                }
                :if ($ok && [:len $fip] > 0) do={
                  [$run ("/file add name=\"" . $dataDir . "/xui-tls.env\" contents=\"XUI_TLS=\\\"off\\\"\\nXUI_TLS_IP=\\\"" . $fip . "\\\"\\nXUI_TLS_SUBPORT=\\\"" . $subPub . "\\\"\\n\"")]
                }
                :if ($ok) do={
                  :set init true
                  :put "  DONE  xui-init.sh, xray-template.json and the login are in the data folder"
                } else={
                  :put "  WARN  could not download xui-init.sh / xray-template.json from GitHub; 3x-ui makes its own login (see the end)"
                  :set nWarn ($nWarn + 1)
                }
              } else={ :set login "kept" }
              :local cAdd ("/container add name=" . $ctName . " remote-image=" . $image . " interface=" . $vname . " root-dir=\"" . $rootDir . "\" workdir=/app start-on-boot=yes logging=yes")
              :if ($init) do={ :set cAdd ($cAdd . " entrypoint=/bin/sh cmd=/etc/x-ui/xui-init.sh") }
              :if (![$run ($cAdd . " envlists=xui mountlists=xui")]) do={
                :if (![$run ($cAdd . " envlist=xui mounts=xui")]) do={ :error "could not add the container; see /log print where topics~\"container\"" }
              }
              :local initLog [:len [/log find where message~"xui-init: "]]
              :put ("  DONE  container " . $ctName . " from " . $image . ", root-dir=" . $rootDir . ", data=" . $dataDir)
              :put "        downloading and starting, this can take a few minutes..."
              :local c ([/container find where name=$ctName]->0)
              :local up false
              :for i from=1 to=60 do={
                :if (!$up) do={
                  :do { /container start $c } on-error={}
                  :delay 5s
                  :do { :if ([/container get $c running]) do={ :set up true } } on-error={ :do { :if ([:tostr [/container get $c status]] = "running") do={ :set up true } } on-error={} }
                }
              }
              :if ($up) do={ :put ("  DONE  container " . $ctName . " is running") } else={ :put ("  WARN  container " . $ctName . " is not running after 5 minutes; check /container print and /log print where topics~\"container\""); :set nWarn ($nWarn + 1) }
              # xui-init.sh logs its result; wait for it (only new log lines count)
              :if ($up && $init) do={
                :local res ""
                :for i from=1 to=30 do={
                  :if ([:len $res] = 0) do={
                    :if ([:len [/log find where message~"xui-init: xray template set"]] > 0 && [:len [/log find where message~"xui-init: "]] > $initLog) do={ :set res "ok" }
                    :if ([:len [/log find where message~"xui-init: could not"]] > 0 && [:len [/log find where message~"xui-init: "]] > $initLog) do={ :set res "fail" }
                    :if ([:len $res] = 0) do={ :delay 2s }
                  }
                }
                :if ($res = "ok") do={ :set login "set"; :put "  DONE  panel login trafx and the xray template are set" } else={
                  :put "  WARN  first-start setup did not finish; see /log print where message~\"xui-init\""
                  :set nWarn ($nWarn + 1)
                }
              }
            } else={
              :put ("  ADD   container " . $ctName . " from " . $image . ", root-dir=" . $rootDir); :set nAdd ($nAdd + 1)
              :if ($fresh) do={ :put "        on first start: panel login trafx and the xray template from GitHub" } else={ :put ("        panel data in " . $dataDir . " exists: its login and template are kept") }
            }
          }
        }
      }

      # to-mgmt table and its rule (its routes come from "table add")
      :local mt [/routing table find where name="to-mgmt"]
      :if ([:len $mt] > 0) do={
        :local gws ""
        :foreach r in=[/ip route find where routing-table="to-mgmt"] do={
          :local g [:tostr [/ip route get $r gateway]]
          :if ([:len $g] > 0) do={ :set gws ($gws . " " . $g . "/d" . [/ip route get $r distance]) }
        }
        $out $pass ("  OK    table to-mgmt, routes:" . $gws)
        :if ([:len $gws] = 0) do={ $out $pass "  INFO  to-mgmt has no routes yet; table add will add them" }
      } else={
        :if ($pass = "apply") do={
          /routing table add name=to-mgmt fib comment="xui:mgmt"
          :put "  DONE  table to-mgmt (table add fills it)"
        } else={ :put "  ADD   table to-mgmt"; :set nAdd ($nAdd + 1) }
      }
      :if ([:len [/routing rule find where comment="xui:mgmt"]] > 0) do={ $out $pass "  OK    routing rule xui:mgmt" } else={
        :if ($pass = "apply") do={
          /routing rule add src-address=$net routing-mark=to-mgmt action=lookup-only-in-table table=to-mgmt comment="xui:mgmt"
          :put "  DONE  routing rule xui:mgmt"
        } else={ :put "  ADD   routing rule xui:mgmt"; :set nAdd ($nAdd + 1) }
      }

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
      :if ($iM < 0) do={
        :if ($pass = "apply") do={
          :local pb [/ip firewall mangle find where comment="xui:mgmt-route"]
          :if ([:len $pb] > 0) do={
            /ip firewall mangle add chain=prerouting src-address=$net connection-mark=no-mark connection-nat-state=!dstnat dst-address-type=!local action=mark-connection new-connection-mark=xui-mgmt passthrough=yes comment="xui:mgmt" place-before=($pb->0)
          } else={
            /ip firewall mangle add chain=prerouting src-address=$net connection-mark=no-mark connection-nat-state=!dstnat dst-address-type=!local action=mark-connection new-connection-mark=xui-mgmt passthrough=yes comment="xui:mgmt"
          }
          :put "  DONE  mangle xui:mgmt"
        } else={ :put "  ADD   mangle xui:mgmt"; :set nAdd ($nAdd + 1) }
      }
      :if ($iR < 0) do={
        :if ($pass = "apply") do={
          /ip firewall mangle add chain=prerouting src-address=$net connection-mark=xui-mgmt action=mark-routing new-routing-mark=to-mgmt passthrough=no comment="xui:mgmt-route"
          :put "  DONE  mangle xui:mgmt-route"
        } else={ :put "  ADD   mangle xui:mgmt-route"; :set nAdd ($nAdd + 1) }
      }
      :if ($iM >= 0 && $iR >= 0) do={
        :if ($iM > $iT && $iR > $iM) do={ $out $pass "  OK    mangle xui:mgmt and xui:mgmt-route, after all table rules" } else={ :put ("  WARN  mangle order wrong: last table rule #" . $iT . ", xui:mgmt #" . $iM . ", xui:mgmt-route #" . $iR); :set nWarn ($nWarn + 1) }
      }
      :if ([:len [/ip firewall mangle find where comment="xui:mss-clients"]] > 0) do={ $out $pass "  OK    mangle xui:mss-clients" } else={
        :if ($pass = "apply") do={
          /ip firewall mangle add chain=forward dst-address=$net protocol=tcp tcp-flags=syn tcp-mss=1261-65535 action=change-mss new-mss=1260 passthrough=yes comment="xui:mss-clients"
          :put "  DONE  mangle xui:mss-clients"
        } else={ :put "  ADD   mangle xui:mss-clients"; :set nAdd ($nAdd + 1) }
      }
      :if ([:len [/ip firewall mangle find where comment="xui:mss-tunnels"]] > 0) do={ $out $pass "  OK    mangle xui:mss-tunnels" } else={
        :if ($pass = "apply") do={
          /ip firewall mangle add chain=forward src-address=$net protocol=tcp tcp-flags=syn tcp-mss=1281-65535 action=change-mss new-mss=1280 passthrough=yes comment="xui:mss-tunnels"
          :put "  DONE  mangle xui:mss-tunnels"
        } else={ :put "  ADD   mangle xui:mss-tunnels"; :set nAdd ($nAdd + 1) }
      }

      # nat
      :local keep [/ip firewall nat find where comment="xui:keep-client-ip"]
      # srcnat rules in order; xui:hairpin and xui:hairpin-caddy may stand above xui:keep-client-ip
      :local sn ({})
      :foreach r in=[/ip firewall nat find where chain=srcnat !dynamic] do={
        :if ([:pick [:tostr [/ip firewall nat get $r comment]] 0 11] != "xui:hairpin") do={ :set sn ($sn, $r) }
      }
      :if ([:len $keep] = 0) do={
        :if ($pass = "apply") do={
          :if ([:len $sn] > 0) do={
            /ip firewall nat add chain=srcnat dst-address=$net action=accept comment="xui:keep-client-ip" place-before=($sn->0)
          } else={
            /ip firewall nat add chain=srcnat dst-address=$net action=accept comment="xui:keep-client-ip"
          }
          :put "  DONE  nat xui:keep-client-ip (first srcnat rule)"
        } else={ :put "  ADD   nat xui:keep-client-ip (first srcnat rule)"; :set nAdd ($nAdd + 1) }
      } else={
        :if (($sn->0) = ($keep->0)) do={ $out $pass "  OK    nat xui:keep-client-ip is the first srcnat rule" } else={ :put "  WARN  nat xui:keep-client-ip is not the first srcnat rule"; :set nWarn ($nWarn + 1) }
      }
      # hairpin: an xui user opening the panel on the router's public ip comes from the container
      # (<prefix>x -> router ip:1422). The dstnat rules xui:hairpin-panel/-sub below send it to the
      # panel; this masquerade makes the panel answer through the router, not straight to .x
      # (users of the router's own VPNs need no masquerade: the panel answers via its gateway)
      :local hp [/ip firewall nat find where comment="xui:hairpin"]
      :if ([:len $hp] = 0) do={
        :if ($pass = "apply") do={
          :local k [/ip firewall nat find where comment="xui:keep-client-ip"]
          /ip firewall nat add chain=srcnat src-address=$net dst-address=$panelIp action=masquerade comment="xui:hairpin" place-before=($k->0)
          :put "  DONE  nat xui:hairpin (above xui:keep-client-ip)"
        } else={ :put "  ADD   nat xui:hairpin (panel from inside the VPN)"; :set nAdd ($nAdd + 1) }
      } else={
        :local iH -1
        :local iK -1
        :local i 0
        :foreach r in=[/ip firewall nat find where chain=srcnat !dynamic] do={
          :local c [:tostr [/ip firewall nat get $r comment]]
          :if ($c = "xui:hairpin") do={ :set iH $i }
          :if ($c = "xui:keep-client-ip") do={ :set iK $i }
          :set i ($i + 1)
        }
        :if ($iK < 0 || $iH < $iK) do={ $out $pass "  OK    nat xui:hairpin" } else={ :put "  WARN  nat xui:hairpin must be above xui:keep-client-ip"; :set nWarn ($nWarn + 1) }
      }
      :if ([:len [/ip firewall nat find where comment="xui:masquerade"]] > 0) do={ $out $pass "  OK    nat xui:masquerade" } else={
        :if ($pass = "apply") do={
          /ip firewall nat add chain=srcnat src-address=$net action=masquerade comment="xui:masquerade"
          :put "  DONE  nat xui:masquerade"
        } else={ :put "  ADD   nat xui:masquerade"; :set nAdd ($nAdd + 1) }
      }
      :foreach c in={"xui:panel";"xui:sub"} do={
        :local pub $panelPub
        :local inner $panelIn
        :if ($c = "xui:sub") do={ :set pub $subPub; :set inner $subIn }
        :local n [/ip firewall nat find where comment=$c]
        :if ([:len $n] > 0) do={
          :local r ($n->0)
          $out $pass ("  OK    nat " . $c . ": " . [/ip firewall nat get $r in-interface] . ":" . [/ip firewall nat get $r dst-port] . " -> " . [/ip firewall nat get $r to-addresses] . ":" . [/ip firewall nat get $r to-ports])
          :if ([:len $wanDet] > 0 && [/ip firewall nat get $r in-interface] != $wanDet) do={ :put ("  WARN  " . $c . " in-interface is not the detected WAN " . $wanDet); :set nWarn ($nWarn + 1) }
        } else={
          :local other 0
          :foreach r in=[/ip firewall nat find where chain=dstnat protocol="tcp" dst-port=$pub] do={
            :if ([:pick [:tostr [/ip firewall nat get $r comment]] 0 12] != "xui:hairpin-") do={ :set other ($other + 1) }
          }
          :if ($other > 0) do={
            :put ("  WARN  another dstnat rule already uses tcp/" . $pub . "; change the " . $c . " port at the top of xui.rsc"); :set nWarn ($nWarn + 1)
          } else={
            :if ($pass = "apply") do={
              /ip firewall nat add chain=dstnat in-interface=$wanDet dst-address-type=local protocol=tcp dst-port=$pub action=dst-nat to-addresses=$panelIp to-ports=$inner comment=$c
              :put ("  DONE  nat " . $c . ": " . $wanDet . ":" . $pub . " -> " . $panelIp . ":" . $inner)
            } else={ :put ("  ADD   nat " . $c . ": " . $wanDet . ":" . $pub . " -> " . $panelIp . ":" . $inner); :set nAdd ($nAdd + 1) }
          }
        }
        # the same port from anywhere but the WAN: xui users (from the container) and the router's
        # own VPN/LAN users (wireguard, ppp) opening the router's public ip. No fixed public ip in it.
        :local hc ("xui:hairpin-" . [:pick $c 4 [:len $c]])
        :local hr [/ip firewall nat find where comment=$hc]
        :if ([:len $hr] > 0) do={
          :if ([:len [:tostr [/ip firewall nat get ($hr->0) src-address]]] = 0) do={ $out $pass ("  OK    nat " . $hc) } else={
            :put ("  WARN  nat " . $hc . " is limited to a source address (older xui); fix: /ip firewall nat unset [find comment=\"" . $hc . "\"] src-address"); :set nWarn ($nWarn + 1)
          }
        } else={
          :if ($pass = "apply") do={
            /ip firewall nat add chain=dstnat dst-address-type=local protocol=tcp dst-port=$pub action=dst-nat to-addresses=$panelIp to-ports=$inner comment=$hc
            :put ("  DONE  nat " . $hc . ": router:" . $pub . " from inside (VPN, LAN) -> " . $panelIp . ":" . $inner)
          } else={ :put ("  ADD   nat " . $hc . " (" . $c . " port from inside the VPN)"); :set nAdd ($nAdd + 1) }
        }
      }

      # filter
      :local fi [/ip firewall filter find where comment~"^xui:input"]
      :if ([:len $fi] > 0) do={
        :local hasDrop false
        :foreach r in=$fi do={ :if ([/ip firewall filter get $r action] = "drop") do={ :set hasDrop true } }
        :if ($hasDrop) do={ $out $pass ("  OK    filter xui:input (" . [:len $fi] . " rules)") } else={ :put "  WARN  filter xui:input has no drop rule"; :set nWarn ($nWarn + 1) }
      } else={
        :if ($pass = "apply") do={
          # at the top of input: the container may ask the router for DNS, nothing else
          :local fin [/ip firewall filter find where chain=input !dynamic]
          :if ([:len $fin] > 0) do={
            /ip firewall filter add chain=input src-address=$net dst-address=($prefix . "1") protocol=udp dst-port=53 action=accept comment="xui:input-dns" place-before=($fin->0)
            /ip firewall filter add chain=input src-address=$net dst-address=($prefix . "1") protocol=tcp dst-port=53 action=accept comment="xui:input-dns" place-before=($fin->0)
            /ip firewall filter add chain=input src-address=$net action=drop comment="xui:input" place-before=($fin->0)
          } else={
            /ip firewall filter add chain=input src-address=$net dst-address=($prefix . "1") protocol=udp dst-port=53 action=accept comment="xui:input-dns"
            /ip firewall filter add chain=input src-address=$net dst-address=($prefix . "1") protocol=tcp dst-port=53 action=accept comment="xui:input-dns"
            /ip firewall filter add chain=input src-address=$net action=drop comment="xui:input"
          }
          :put "  DONE  filter xui:input (dns to the router, drop the rest)"
        } else={ :put "  ADD   filter xui:input"; :set nAdd ($nAdd + 1) }
      }
      :local ft [/ip firewall filter find where action=fasttrack-connection !disabled !dynamic]
      :if ([:len $ft] > 0) do={
        :if ([:len [/ip firewall filter find where comment="xui:no-fasttrack"]] > 0) do={ $out $pass "  OK    filter xui:no-fasttrack (fasttrack rule exists)" } else={
          :if ($pass = "apply") do={
            /ip firewall filter add chain=forward src-address=$net connection-state=established,related action=accept comment="xui:no-fasttrack" place-before=($ft->0)
            /ip firewall filter add chain=forward dst-address=$net connection-state=established,related action=accept comment="xui:no-fasttrack" place-before=($ft->0)
            :put "  DONE  filter xui:no-fasttrack above the fasttrack rule"
          } else={ :put "  ADD   filter xui:no-fasttrack above the fasttrack rule"; :set nAdd ($nAdd + 1) }
        }
      } else={ $out $pass "  OK    no fasttrack rule" }

      # ---- end of a pass ----
      :if ($pass = "check") do={
        :put ("result: " . $nAdd . " to add, " . $nWarn . " warnings. Nothing was changed.")
        :if ($sub != "apply") do={
          :if ($nAdd > 0 && $nWarn = 0) do={ :put "to create the ADD items: :global xui; \$xui install apply" }
          :if ($nWarn > 0) do={ :put "fix the warnings first, then run :global xui; \$xui install again" }
          :return ""
        }
        :if ($nWarn > 0) do={ :error "install apply refused: fix the warnings first" }
        :if ($nAdd = 0) do={ :put "nothing to add."; :return "" }
      } else={
        :local wip ""
        :foreach a in=[/ip address find where interface=$wanDet] do={
          :if ([:len $wip] = 0) do={ :local ad [:tostr [/ip address get $a address]]; :set wip [:pick $ad 0 [:find $ad "/"]] }
        }
        :put ""
        :if ($nWarn > 0) do={ :put "install finished with warnings (see above)." } else={ :put "install finished." }
        :put "next:"
        :put ("  1. open the panel: http://" . $wip . ":" . $panelPub)
        :if ($login = "set") do={
          :put ("     user: trafx   password: " . $pw . "   (the xray template is already set)")
          :put "     change the password in the panel settings when you can."
        }
        :if ($login = "log") do={
          :put "     login: /log print where message~\"Username\"   then change it in the panel settings"
          :put "     and set the xray template: https://github.com/TrafXCloud/mikrotik-xui/blob/main/xray-template.json"
        }
        :if ($login = "kept") do={ :put "     login and xray template are the old ones (panel data was kept)" }
        :put "     https for the panel (recommended, before you log in): :global xui; \$xui tls apply"
        :if ([:len $tables] = 0) do={ :put "  2. :global xui; \$xui table add <routing table>      (one per tunnel; the first one also carries the panel and dns)" }
        :if ([:len $portTable] = 0) do={ :put "  3. :global xui; \$xui port add <port> <table>, then create the inbound on that port in the panel" }
        :if ([:len $tables] > 0 && [:len $portTable] > 0) do={ :put "  2. see your tables and ports: :global xui; \$xui list" }
        :return ""
      }
    }
  }

  # ---- tls ----
  # "tls apply": Caddy (own container on its own veth) in front of the panel and the subscription,
  #   with a publicly trusted Let's Encrypt certificate for the router's ip (6-day, Caddy renews it
  #   without a restart). "tls apply <domain>": the same for a domain whose A record is the router's
  #   ip (90-day certificate); the panel and the subscription links then use the domain. Router port 80 goes to Caddy for the http-01 check. The panel itself stays
  #   plain http, reachable only from the bridge. Caddy first gets the certificate; only then the
  #   public ports move to it, so a failed certificate leaves the panel as it was.
  # "tls apply self": self-signed certificate made inside the 3x-ui container (no port 80 needed;
  #   programs that check certificates, such as a management panel, refuse it).
  # "tls off": plain http again.
  # The router writes xui-tls.env into the panel data folder and restarts 3x-ui; xui-init.sh does
  # the rest inside the container, so no key passes through the router or its log.
  :if ($cmd = "tls") do={
    :if ([:len $sub] > 0 && $sub != "apply" && $sub != "off") do={ :error "usage: \$xui tls [apply [self | <domain>] | off]" }
    :local want "acme"
    :local dom ""
    :if ($a3 = "self") do={ :set want "self" } else={ :if ($sub = "apply") do={ :set dom $a3 } }
    :if ($sub = "off") do={ :set want "off" }
    :if ([:len $dom] > 0) do={
      :local bad ("\"" . $dom . "\" is not a domain: write it like panel.example.com, in small letters (or use: \$xui tls apply self)")
      :local okc "abcdefghijklmnopqrstuvwxyz0123456789.-"
      :for i from=0 to=([:len $dom] - 1) do={
        :if ([:typeof [:find $okc [:pick $dom $i]]] != "num") do={ :error $bad }
      }
      :local l0 [:pick $dom 0 1]
      :local l9 [:pick $dom ([:len $dom] - 1)]
      :if ([:typeof [:find $dom "."]] != "num" || $l0 = "." || $l0 = "-" || $l9 = "." || $l9 = "-") do={ :error $bad }
      :if ([:typeof [:toip $dom]] = "ip") do={ :error "that is an ip, not a domain; for the router ip just run: \$xui tls apply" }
    }
    :local cs [/container find where interface=$veth]
    :if ([:len $cs] = 0) do={ :error ("no container on " . $veth . "; run \$xui install apply first") }
    :local c ($cs->0)
    :local ccmd ""
    :do { :set ccmd [:tostr [/container get $c cmd]] } on-error={}
    :if ([:typeof [:find $ccmd "xui-init.sh"]] != "num") do={ :error "this container was not made by \$xui install (it does not start xui-init.sh); set the certificate in the panel settings instead" }
    :local dd ""
    :foreach q in={"list";"name"} do={
      :if ([:len $dd] = 0) do={
        :do { :local f [:parse (":return [/container mounts get ([find where " . $q . "=xui]->0) src]")]; :set dd [:tostr [$f]] } on-error={}
      }
    }
    :if ([:pick $dd 0 1] = "/") do={ :set dd [:pick $dd 1 [:len $dd]] }
    :if ([:len $dd] = 0) do={ :error "no container mount named xui; cannot find the panel data folder" }
    :local wip ""
    :foreach a in=[/ip address find where interface=$wan] do={
      :if ([:len $wip] = 0) do={ :local ad [:tostr [/ip address get $a address]]; :set wip [:pick $ad 0 [:find $ad "/"]] }
    }
    :if ([:len $wip] = 0) do={ :error "no ip on the WAN (in-interface of nat rule xui:panel); run \$xui install" }
    # what the new certificate is for: the router ip, or the domain
    :local host $wip
    :if ([:len $dom] > 0) do={ :set host $dom }
    # Caddy's folder sits next to the panel data folder; its certificates are kept in etc/data
    :local ls -1
    :for i from=0 to=([:len $dd] - 1) do={ :if ([:pick $dd $i] = "/") do={ :set ls $i } }
    :local cdir $caddyName
    :if ($ls > 0) do={ :set cdir ([:pick $dd 0 $ls] . "/" . $caddyName) }
    :local hasCert do={
      :return ([:len [/file find where name~($1 . "/etc/data/caddy/certificates/") name~($2 . ".crt\$")]] > 0)
    }
    # what Caddy's certificate is for now (XUI_HOST; a Caddy from before domains has only XUI_IP)
    :local chost ""
    :local cold ""
    :foreach e in=[/container envs find] do={
      :local en ""
      :do { :set en [:tostr [/container envs get $e list]] } on-error={ :do { :set en [:tostr [/container envs get $e name]] } on-error={} }
      :if ($en = $caddyName) do={
        :local k [:tostr [/container envs get $e key]]
        :if ($k = "XUI_HOST") do={ :set chost [:tostr [/container envs get $e value]] }
        :if ($k = "XUI_IP") do={ :set cold [:tostr [/container envs get $e value]] }
      }
    }
    :if ([:len $chost] = 0) do={ :set chost $cold }
    # current mode: acme = the public panel port goes to Caddy; self = a self-signed certificate is there
    :local acmeOn false
    :foreach r in=[/ip firewall nat find where comment="xui:panel"] do={ :if ([:tostr [/ip firewall nat get $r to-addresses]] = $caddyIp) do={ :set acmeOn true } }
    :local cip ""
    :foreach f in=[/file find where name=($dd . "/tls/panel.ip")] do={ :do { :set cip [:tostr [/file get $f contents]] } on-error={} }
    :if ([:len $cip] > 0 && [:pick $cip ([:len $cip] - 1)] = "\n") do={ :set cip [:pick $cip 0 ([:len $cip] - 1)] }
    :local selfOn ([:len [/file find where name=($dd . "/tls/panel.crt")]] > 0)
    # the subscription link base xui-init.sh set last (none from an older xui-init.sh)
    :local subSet ""
    :local hasSubSet false
    :foreach f in=[/file find where name=($dd . "/xui-sub.txt")] do={ :set hasSubSet true; :do { :set subSet [:tostr [/file get $f contents]] } on-error={} }
    :if ([:len $subSet] > 0 && [:pick $subSet ([:len $subSet] - 1)] = "\n") do={ :set subSet [:pick $subSet 0 ([:len $subSet] - 1)] }
    :local shost $wip
    :if ($acmeOn && [:len $chost] > 0) do={ :set shost $chost }
    :local subWant ("http://" . $wip . ":" . $subPub)
    :if ($acmeOn) do={ :set subWant ("https://" . $shost . ":" . $subPub) }

    :if ([:len $sub] = 0) do={
      :if ($hasSubSet && $subSet != $subWant) do={
        :local again "\$xui tls off"
        :if ($acmeOn) do={
          :set again "\$xui tls apply"
          :if ($shost != $wip) do={ :set again ($again . " " . $shost) }
        } else={ :if ($selfOn) do={ :set again "\$xui tls apply self" } }
        :put ("WARNING: the subscription links in the panel are " . $subSet . "/..., not " . $subWant . "/...; run :global xui; " . $again . " again")
      }
      :if ($acmeOn) do={
        :local cert "certificate NOT there yet: see /log print where message~\"$caddyName\""
        :if ([$hasCert $cdir $shost]) do={ :set cert "Let's Encrypt certificate, Caddy renews it on its own" }
        :put ("panel: https://" . $shost . ":" . $panelPub . "   subscription: https://" . $shost . ":" . $subPub . "  (" . $cert . ")")
        :if ($shost != $wip) do={
          :local rip ""
          :do { :set rip [:tostr [:resolve $shost]] } on-error={}
          :if ($rip != $wip) do={ :put ("WARNING: " . $shost . " points to " . $rip . ", not to the router ip " . $wip . "; fix its A record, or for the ip: :global xui; \$xui tls apply") }
        }
        :put "to go back to http: :global xui; \$xui tls off"
      } else={
        :if ($selfOn) do={
          :put ("panel: https://" . $wip . ":" . $panelPub . "  (self-signed certificate for " . $cip . "; subscription stays http)")
          :if ($cip != $wip) do={ :put "WARNING: the router ip changed; run :global xui; \$xui tls apply self again" }
          :put "for a trusted certificate: :global xui; \$xui tls apply   (needs router port 80 from the internet)"
        } else={
          :put ("panel: http://" . $wip . ":" . $panelPub . "  (no tls: the panel password crosses the internet unencrypted)")
          :put "to turn https on: :global xui; \$xui tls apply   (Let's Encrypt; router port 80 goes to Caddy)"
          :put "  with a domain:    :global xui; \$xui tls apply panel.example.com   (its A record must be the router ip)"
          :put "  without port 80:  :global xui; \$xui tls apply self   (self-signed; browsers warn, management programs refuse it)"
        }
      }
      :return ""
    }

    :if ($want = "off" && !$acmeOn && !$selfOn && $subSet = $subWant) do={ :put ("tls is already off: http://" . $wip . ":" . $panelPub); :return "" }
    :if ($want = "self" && !$acmeOn && $selfOn && $cip = $wip && $subSet = $subWant) do={ :put ("self-signed https is already on: https://" . $wip . ":" . $panelPub); :return "" }

    # ---- checks before anything changes ----
    :local br ""
    :if ($want = "acme") do={
      :local ipv [:toip $wip]
      :if ($ipv in 10.0.0.0/8 || $ipv in 172.16.0.0/12 || $ipv in 192.168.0.0/16 || $ipv in 100.64.0.0/10) do={
        :error ("the WAN ip " . $wip . " is private (the router is behind another NAT): Let's Encrypt cannot reach it. Use: \$xui tls apply self")
      }
      :foreach r in=[/ip firewall nat find where chain=dstnat protocol="tcp" dst-port="80" !disabled] do={
        :if ([:tostr [/ip firewall nat get $r comment]] != "xui:acme") do={ :error "another dstnat rule already uses tcp/80; Caddy needs router port 80 for Let's Encrypt. Use: \$xui tls apply self" }
      }
      :foreach a in=[/ip address find where address=($prefix . "1/24")] do={ :set br [/ip address get $a interface] }
      :if ([:len $br] = 0) do={ :error ("no bridge with " . $prefix . "1/24; run \$xui install") }
      # Let's Encrypt checks the domain through port 80 of the ip it points to: that must be this router
      :if ([:len $dom] > 0) do={
        :local rip ""
        :do { :set rip [:tostr [:resolve $dom]] } on-error={}
        :if ([:len $rip] = 0) do={ :error ("the router cannot find " . $dom . " in DNS. Add an A record " . $dom . " -> " . $wip . ", wait a few minutes, then try again. Nothing was changed.") }
        :if ($rip != $wip) do={ :error ($dom . " points to " . $rip . ", not to this router (" . $wip . "). Set its A record to " . $wip . " (on Cloudflare: DNS only, grey cloud), wait a few minutes, then try again. Nothing was changed.") }
      }
      :if ($acmeOn && $chost != $host) do={ :put ("  NOTE  the certificate moves from " . $chost . " to " . $host) }
    }

    # ---- xui-init.sh and the Caddyfile in the data folders: get current ones from GitHub ----
    # Download to a side name first, so a failed or stale (GitHub cache) download replaces nothing.
    :local hasText do={
      :local ok false
      :foreach f in=[/file find where name=$1] do={ :do { :set ok ([:typeof [:find [/file get $f contents] $2]] = "num") } on-error={} }
      :return $ok
    }
    :local getFiles ({"xui-init.sh"=$dd})
    :if ($want = "acme") do={ :set ($getFiles->"Caddyfile") ($cdir . "/etc") }
    :foreach fn,dir in=$getFiles do={
      :local mark "XUI_TLS_HOST"
      :if ($fn = "Caddyfile") do={ :set mark "XUI_PROFILE" }
      :local dst ($dir . "/" . $fn)
      :if (![$hasText $dst $mark]) do={
        :local tmpF ($dst . ".new")
        :do { /file remove [find where name=$tmpF] } on-error={}
        :do { :local r [/tool fetch url=($repo . "/" . $fn) dst-path=$tmpF as-value] } on-error={}
        :delay 1s
        :local good [$hasText $tmpF $mark]
        :do { /file remove [find where name=$tmpF] } on-error={}
        :if (!$good) do={ :error ("could not get the current " . $fn . " from GitHub (no internet, or GitHub still serves an old copy: try again in a few minutes). Nothing was changed.") }
        :do { :local r [/tool fetch url=($repo . "/" . $fn) dst-path=$dst as-value] } on-error={}
        :delay 1s
        :if (![$hasText $dst $mark]) do={ :error ("could not write " . $dst . "; nothing else was changed") }
        :put ("  DONE  " . $dst . " updated")
      }
    }

    # ---- acme, step 1: Caddy gets its certificate (the public panel ports do not move yet) ----
    :if ($want = "acme") do={
      :if ([:len [/interface veth find where name=$caddyVeth]] = 0) do={
        /interface veth add name=$caddyVeth address=($caddyIp . "/24") gateway=($prefix . "1") comment="xui:caddy"
        /interface bridge port add bridge=$br interface=$caddyVeth comment="xui:caddy"
        :put ("  DONE  veth " . $caddyVeth . " with " . $caddyIp . ", port of " . $br)
      }
      # env and mount lists, made fresh every time (the router ip may have changed)
      :foreach m in={"envs";"mounts"} do={
        :foreach q in={"list";"name"} do={ [$run ("/container " . $m . " remove [find where " . $q . "=" . $caddyName . "]")] }
      }
      # Let's Encrypt gives an ip only the 6-day "shortlived" certificate; a domain gets the usual 90 days
      :local prof "shortlived"
      :if ([:len $dom] > 0) do={ :set prof "classic" }
      :local envs ({"XUI_IP"=$wip; "XUI_HOST"=$host; "XUI_PROFILE"=$prof; "XUI_PANEL_PORT"=$panelPub; "XUI_PANEL"=($panelIp . ":" . $panelIn); "XUI_SUB_PORT"=$subPub; "XUI_SUB"=($panelIp . ":" . $subIn); "XDG_DATA_HOME"="/etc/caddy/data"; "XDG_CONFIG_HOME"="/etc/caddy/config"})
      :foreach k,v in=$envs do={
        :if (![$run ("/container envs add list=" . $caddyName . " key=" . $k . " value=\"" . $v . "\"")]) do={ [$run ("/container envs add name=" . $caddyName . " key=" . $k . " value=\"" . $v . "\"")] }
      }
      :if (![$run ("/container mounts add list=" . $caddyName . " src=\"" . $cdir . "/etc\" dst=/etc/caddy")]) do={ [$run ("/container mounts add name=" . $caddyName . " src=\"" . $cdir . "/etc\" dst=/etc/caddy")] }
      # port 80 to Caddy before it starts: its first try comes at once, and without this rule
      # Let's Encrypt reaches the router's own www service (404) and Caddy waits a minute to retry
      :if ([:len [/ip firewall nat find where comment="xui:acme"]] = 0) do={
        /ip firewall nat add chain=dstnat in-interface=$wan dst-address-type=local protocol=tcp dst-port=80 action=dst-nat to-addresses=$caddyIp to-ports=80 comment="xui:acme"
        :put ("  DONE  nat xui:acme: " . $wan . ":80 -> " . $caddyIp . ":80 (Let's Encrypt check)")
      }
      :foreach s in=[/ip service find where name=www !disabled port=80] do={ :put "  NOTE  Webfig (www) on port 80 no longer opens from the WAN: Caddy has that port there" }
      :local cc [/container find where name=$caddyName]
      :if ([:len $cc] = 0) do={
        :local cAdd ("/container add name=" . $caddyName . " remote-image=" . $caddyImage . " interface=" . $caddyVeth . " root-dir=\"" . $cdir . "/root\" start-on-boot=yes logging=yes")
        :if (![$run ($cAdd . " envlists=" . $caddyName . " mountlists=" . $caddyName)]) do={
          :if (![$run ($cAdd . " envlist=" . $caddyName . " mounts=" . $caddyName)]) do={ :error "could not add the caddy container; see /log print where topics~\"container\"" }
        }
        :put ("  DONE  container " . $caddyName . " from " . $caddyImage . " (downloading, this can take a minute...)")
        :set cc [/container find where name=$caddyName]
      } else={
        # restart so it reads the new env
        :do { /container stop ($cc->0) } on-error={}
        :local i 0
        :while ([$ctRunning ($cc->0)] && $i < 30) do={ :delay 2s; :set i ($i + 1) }
      }
      :local up false
      :for j from=1 to=60 do={
        :if (!$up) do={
          :do { /container start ($cc->0) } on-error={}
          :delay 5s
          :set up [$ctRunning ($cc->0)]
        }
      }
      :if (!$up) do={ :error ("container " . $caddyName . " is not running after 5 minutes; check /container print and /log print where topics~\"container\". The panel was not changed.") }
      :put ("  DONE  container " . $caddyName . " is running")
      :put "        waiting for the Let's Encrypt certificate (up to 2 minutes)..."
      :local got false
      :for j from=1 to=40 do={
        :if (!$got) do={ :set got [$hasCert $cdir $host]; :if (!$got) do={ :delay 3s } }
      }
      :if (!$got) do={
        :error ("no certificate yet for " . $host . "; the panel was not changed and Caddy keeps trying. Router port 80 must be reachable from the internet. See /log print where message~\"" . $caddyName . "\" (look for \"challenge failed\"), then run the same \$xui tls apply again; or \$xui tls apply self")
      }
      :put ("  DONE  Let's Encrypt certificate for " . $host)
    }

    # ---- going away from acme: the public ports back to the panel itself ----
    :if ($want != "acme" && $acmeOn) do={
      :foreach cmt in={"xui:panel";"xui:hairpin-panel"} do={ /ip firewall nat set [find where comment=$cmt] to-addresses=$panelIp to-ports=$panelIn }
      :foreach cmt in={"xui:sub";"xui:hairpin-sub"} do={ /ip firewall nat set [find where comment=$cmt] to-addresses=$panelIp to-ports=$subIn }
      /ip firewall nat remove [find where comment="xui:acme" or comment="xui:hairpin-caddy"]
      :put ("  DONE  panel and subscription ports back to " . $panelIp)
    }

    # ---- 3x-ui: xui-tls.env and a restart (skipped when only Caddy was refreshed) ----
    :local need true
    :if ($want = "acme" && $acmeOn && $chost = $host && $subSet = ("https://" . $host . ":" . $subPub)) do={ :set need false }
    :if ($need) do={
      :local envF ($dd . "/xui-tls.env")
      :do { /file remove [find where name=$envF] } on-error={}
      :local mode "proxy"
      :if ($want = "self") do={ :set mode "self" }
      :if ($want = "off") do={ :set mode "off" }
      :local body ("XUI_TLS=\\\"" . $mode . "\\\"\\nXUI_TLS_IP=\\\"" . $wip . "\\\"\\nXUI_TLS_HOST=\\\"" . $host . "\\\"\\nXUI_TLS_SUBPORT=\\\"" . $subPub . "\\\"\\nXUI_TLS_PROXY=\\\"" . $caddyIp . "\\\"\\n")
      :if (![$run ("/file add name=\"" . $envF . "\" contents=\"" . $body . "\"")]) do={ :error ("could not write " . $envF) }
      :local nLog [:len [/log find where message~"xui-tls: "]]
      :local cn [/container get $c name]
      :put ("        restarting container " . $cn . " (xui users are cut for about 10 seconds)...")
      :do { /container stop $c } on-error={}
      :local i 0
      :while ([$ctRunning $c] && $i < 30) do={ :delay 2s; :set i ($i + 1) }
      :if ([$ctRunning $c]) do={ :error ("container " . $cn . " did not stop in 60s; it applies the tls mode on its next start") }
      :local up false
      :for j from=1 to=24 do={
        :if (!$up) do={
          :do { /container start $c } on-error={}
          :delay 5s
          :set up [$ctRunning $c]
        }
      }
      :if (!$up) do={ :error ("container " . $cn . " is not running after 2 minutes; check /container print and /log print where topics~\"container\"") }
      :local res ""
      :for j from=1 to=30 do={
        :if ([:len $res] = 0) do={
          :local lg [/log find where message~"xui-tls: "]
          :if ([:len $lg] > $nLog) do={ :set res [/log get ($lg->([:len $lg] - 1)) message] } else={ :delay 2s }
        }
      }
      :if ([:len $res] = 0) do={ :error "no xui-tls line in the log; see /log print where message~\"xui-\"" }
      :if ([:typeof [:find $res "could not"]] = "num") do={ :error $res }
      :put ("  OK    " . $res)
    }

    # ---- acme, step 2: the public panel and subscription ports move to Caddy ----
    :if ($want = "acme") do={
      :foreach cmt in={"xui:panel";"xui:hairpin-panel"} do={ /ip firewall nat set [find where comment=$cmt] to-addresses=$caddyIp to-ports=$panelPub }
      :foreach cmt in={"xui:sub";"xui:hairpin-sub"} do={ /ip firewall nat set [find where comment=$cmt] to-addresses=$caddyIp to-ports=$subPub }
      # like xui:hairpin: xui users reaching Caddy through the router's public ip
      :if ([:len [/ip firewall nat find where comment="xui:hairpin-caddy"]] = 0) do={
        :local k [/ip firewall nat find where comment="xui:keep-client-ip"]
        :if ([:len $k] > 0) do={
          /ip firewall nat add chain=srcnat src-address=$net dst-address=$caddyIp action=masquerade comment="xui:hairpin-caddy" place-before=($k->0)
        } else={
          /ip firewall nat add chain=srcnat src-address=$net dst-address=$caddyIp action=masquerade comment="xui:hairpin-caddy"
        }
      }
      :put ("  DONE  ports " . $panelPub . " and " . $subPub . " go to Caddy (" . $caddyIp . ")")
      :put ""
      :put ("panel:        https://" . $host . ":" . $panelPub . "   (trusted certificate, no browser warning)")
      :put ("subscription: https://" . $host . ":" . $subPub . "   (the links in the panel are https now)")
      :put "  http:// no longer opens them. Caddy renews the certificate every few days on its own;"
      :put "  router port 80 must stay open to the internet for that."
    }

    # ---- going away from acme, last: remove Caddy (its folder with the certificate is kept) ----
    :if ($want != "acme" && $acmeOn) do={
      :foreach x in=[/container find where name=$caddyName] do={
        :do { /container stop $x } on-error={}
        :local i 0
        :while ([$ctRunning $x] && $i < 30) do={ :delay 2s; :set i ($i + 1) }
      }
      :local i 0
      :while ([:len [/container find where name=$caddyName]] > 0 && $i < 30) do={
        :do { /container remove [find where name=$caddyName] } on-error={}
        :if ([:len [/container find where name=$caddyName]] > 0) do={ :delay 2s }
        :set i ($i + 1)
      }
      :foreach m in={"envs";"mounts"} do={
        :foreach q in={"list";"name"} do={ [$run ("/container " . $m . " remove [find where " . $q . "=" . $caddyName . "]")] }
      }
      /interface bridge port remove [find where comment="xui:caddy"]
      /interface veth remove [find where comment="xui:caddy"]
      :put ("  DONE  container " . $caddyName . " removed (its folder " . $cdir . " with the certificate is kept)")
    }
    :if ($want = "self") do={
      :put ("panel: https://" . $wip . ":" . $panelPub)
      :put "  the browser warns once (self-signed certificate): Advanced, then Proceed / Accept the risk."
      :put "  http:// no longer opens the panel. The subscription port stays http."
    }
    :if ($want = "off") do={ :put ("panel: http://" . $wip . ":" . $panelPub) }
    :return ""
  }

  # ---- uninstall ----
  # without "apply": only lists. Order: ports, then stop the container, then its rules,
  # so the container never sends traffic without the xui rules (it would leave via main).
  :if ($cmd = "uninstall") do={
    :if ([:len $sub] > 0 && $sub != "apply") do={ :error "usage: \$xui uninstall [apply]" }
    :local ap ($sub = "apply")
    :local tag "DEL   "
    :if ($ap) do={ :set tag "DONE  "; :put "xui uninstall apply:" } else={ :put "xui uninstall (nothing is changed):" }
    :local n 0

    # 1. user ports: new connections stop here
    :local pr [/ip firewall nat find where comment~"^xui:port="]
    :foreach r in=$pr do={ :put ("  " . $tag . "nat " . [/ip firewall nat get $r comment] . " " . [/ip firewall nat get $r protocol]) }
    :if ($ap && [:len $pr] > 0) do={ /ip firewall nat remove $pr }
    :set n ($n + [:len $pr])

    # 2. the container on the xui veth. Made by install (veth has comment xui:veth): stop and remove.
    #    Made by hand: only stop it and set start-on-boot=no.
    :local own ([:len [/interface veth find where name=$veth comment="xui:veth"]] > 0)
    :foreach c in=[/container find where interface=$veth] do={
      :local cn [/container get $c name]
      :local rd [:tostr [/container get $c root-dir]]
      :if ($ap) do={
        :do { /container stop $c } on-error={}
        :local i 0
        :while ([$ctRunning $c] && $i < 30) do={ :delay 2s; :set i ($i + 1) }
        :if ([$ctRunning $c]) do={ :error ("container " . $cn . " did not stop in 60s; nothing else was changed. Stop it by hand and run \$xui uninstall apply again") }
        :put ("  DONE  container " . $cn . " stopped")
        :if ($own) do={
          # "stopped" above can come while it is still stopping: retry the remove
          :set i 0
          :while ([:len [/container find where name=$cn]] > 0 && $i < 30) do={
            :do { /container remove [find where name=$cn] } on-error={}
            :if ([:len [/container find where name=$cn]] > 0) do={ :delay 2s }
            :set i ($i + 1)
          }
          :if ([:len [/container find where name=$cn]] > 0) do={ :error ("container " . $cn . " could not be removed in 60s; nothing else was changed. Run \$xui uninstall apply again") }
          :put ("  DONE  container " . $cn . " removed (root-dir " . $rd . ")")
        } else={
          /container set $c start-on-boot=no
          :put ("  DONE  container " . $cn . " start-on-boot=no (not made by xui, so it is kept)")
        }
      } else={
        :if ($own) do={
          :put ("  DEL   container " . $cn . " (stopped, then removed; root-dir " . $rd . ")")
        } else={
          :put ("  STOP  container " . $cn . ": not made by xui, so it is only stopped and start-on-boot=no is set")
          :put  "        (without the xui rules its traffic would leave via main)"
        }
      }
      :set n ($n + 1)
    }
    # env and mount lists made by install (RouterOS 7.20+ list=, older name=). The panel data folder is kept.
    :if ($own) do={
      :local ms ""
      :foreach q in={"list";"name"} do={
        :if ([:len $ms] = 0) do={
          :do { :local f [:parse (":return [/container mounts get ([find where " . $q . "=xui]->0) src]")]; :set ms [:tostr [$f]] } on-error={}
        }
      }
      # mount src may start with "/", /file names do not
      :if ([:pick $ms 0 1] = "/") do={ :set ms [:pick $ms 1 [:len $ms]] }
      :if ([:len $ms] > 0) do={ :put ("  KEEP  panel data folder " . $ms . " (to start over with a new login: /file remove \"" . $ms . "\")") }
      :put ("  " . $tag . "container envs and mounts named xui")
      :if ($ap) do={
        :foreach m in={"envs";"mounts"} do={
          :foreach q in={"list";"name"} do={ [$run ("/container " . $m . " remove [find where " . $q . "=xui]")] }
        }
      }
    }

    # Caddy ("tls apply"): its container, env and mount lists. Its folder (certificate) is kept.
    :foreach x in=[/container find where name=$caddyName] do={
      :if ($ap) do={
        :do { /container stop $x } on-error={}
        :local i 0
        :while ([$ctRunning $x] && $i < 30) do={ :delay 2s; :set i ($i + 1) }
        :set i 0
        :while ([:len [/container find where name=$caddyName]] > 0 && $i < 30) do={
          :do { /container remove [find where name=$caddyName] } on-error={}
          :if ([:len [/container find where name=$caddyName]] > 0) do={ :delay 2s }
          :set i ($i + 1)
        }
        :if ([:len [/container find where name=$caddyName]] > 0) do={ :error ("container " . $caddyName . " could not be removed in 60s; run \$xui uninstall apply again") }
        :put ("  DONE  container " . $caddyName . " removed")
      } else={ :put ("  DEL   container " . $caddyName . " (Caddy for tls; its folder with the certificate is kept)") }
      :set n ($n + 1)
    }
    :if ($ap) do={
      :foreach m in={"envs";"mounts"} do={
        :foreach q in={"list";"name"} do={ [$run ("/container " . $m . " remove [find where " . $q . "=" . $caddyName . "]")] }
      }
    }

    # 3. rules. All have a comment that starts with xui:
    :foreach r in=[/ip firewall mangle find where comment~"^xui:"] do={ :put ("  " . $tag . "mangle " . [/ip firewall mangle get $r comment] . " (" . [/ip firewall mangle get $r action] . ")"); :set n ($n + 1) }
    :if ($ap) do={ /ip firewall mangle remove [find where comment~"^xui:"] }
    :foreach r in=[/routing rule find where comment~"^xui:"] do={ :put ("  " . $tag . "routing rule " . [/routing rule get $r comment]); :set n ($n + 1) }
    :if ($ap) do={ /routing rule remove [find where comment~"^xui:"] }
    :foreach r in=[/ip route find where comment~"^xui:"] do={ :put ("  " . $tag . "route " . [/ip route get $r comment] . " via " . [:tostr [/ip route get $r gateway]]); :set n ($n + 1) }
    :if ($ap) do={ /ip route remove [find where comment~"^xui:"] }
    # port rules were listed (and with apply removed) in step 1
    :foreach r in=[/ip firewall nat find where comment~"^xui:"] do={
      :local c [/ip firewall nat get $r comment]
      :if ([:pick $c 0 9] != "xui:port=") do={ :put ("  " . $tag . "nat " . $c); :set n ($n + 1) }
    }
    :if ($ap) do={ /ip firewall nat remove [find where comment~"^xui:"] }
    :foreach r in=[/ip firewall filter find where comment~"^xui:"] do={ :put ("  " . $tag . "filter " . [/ip firewall filter get $r comment] . " (" . [/ip firewall filter get $r action] . ")"); :set n ($n + 1) }
    :if ($ap) do={ /ip firewall filter remove [find where comment~"^xui:"] }

    # 4. to-mgmt: removed only if install made it and no route without an xui: comment is left in it.
    #    Blackholes do not count: kill-switch scripts add one to every table; they go with the table.
    :local mt [/routing table find where name="to-mgmt" comment="xui:mgmt"]
    :if ([:len $mt] > 0) do={
      :local left 0
      :foreach r in=[/ip route find where routing-table="to-mgmt" !blackhole] do={
        :if ([:pick [:tostr [/ip route get $r comment]] 0 4] != "xui:") do={ :set left ($left + 1) }
      }
      :if ($left > 0) do={
        :put ("  KEEP  table to-mgmt: it has " . $left . " routes that xui did not make")
      } else={
        :local nbh [:len [/ip route find where routing-table="to-mgmt" blackhole]]
        :do { :set nbh ($nbh + [:len [/ipv6 route find where routing-table="to-mgmt" blackhole]]) } on-error={}
        :if ($nbh > 0) do={ :put ("  " . $tag . "table to-mgmt and its " . $nbh . " blackhole routes") } else={ :put ("  " . $tag . "table to-mgmt") }
        :if ($ap) do={
          /ip route remove [find where routing-table="to-mgmt" blackhole]
          :do { /ipv6 route remove [find where routing-table="to-mgmt" blackhole] } on-error={}
          /routing table remove $mt
        }
        :set n ($n + 1)
      }
    } else={
      :if ([:len [/routing table find where name="to-mgmt"]] > 0) do={ :put "  KEEP  table to-mgmt (not made by xui)" }
    }

    # 5. veth and bridge, only the ones install made
    :foreach v in=[/interface veth find where comment="xui:veth" or comment="xui:caddy"] do={
      :local vn [/interface veth get $v name]
      :put ("  " . $tag . "veth " . $vn)
      :if ($ap) do={
        /interface bridge port remove [find where interface=$vn]
        /interface veth remove $v
      }
      :set n ($n + 1)
    }
    :foreach a in=[/ip address find where comment="xui:bridge"] do={
      :put ("  " . $tag . "ip address " . [/ip address get $a address] . " on " . [/ip address get $a interface])
      :set n ($n + 1)
    }
    :if ($ap) do={ /ip address remove [find where comment="xui:bridge"] }
    :foreach b in=[/interface bridge find where comment="xui:bridge"] do={
      :local bn [/interface bridge get $b name]
      :local other 0
      :foreach p in=[/interface bridge port find where bridge=$bn] do={
        :local pc [:tostr [/interface bridge port get $p comment]]
        :if ($pc != "xui:veth" && $pc != "xui:caddy") do={ :set other ($other + 1) }
      }
      :if ($other > 0) do={
        :put ("  KEEP  bridge " . $bn . ": it has " . $other . " ports that xui did not add")
      } else={
        :put ("  " . $tag . "bridge " . $bn)
        :if ($ap) do={ /interface bridge remove $b }
        :set n ($n + 1)
      }
    }
    :if (!$own && [:len [/interface veth find where name=$veth]] > 0) do={ :put ("  KEEP  veth " . $veth . " and its bridge (not made by xui)") }

    # ---- end ----
    :if ($n = 0) do={ :put "nothing to remove." }
    :if (!$ap) do={
      :put ("result: " . $n . " items. Nothing was changed.")
      :if ($n > 0) do={ :put "to remove them: :global xui; \$xui uninstall apply   (take a backup first: /export file=before-xui-uninstall)" }
    } else={
      :put "uninstall finished. To remove the script itself too:"
      :put "  /system scheduler remove [find name=xui-load]; /file remove xui.rsc; /system script environment remove [find name=xui]"
    }
    :return ""
  }

  :error ("unknown command; try: \$xui help")
}
