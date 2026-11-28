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
# In the terminal start every line with ":global xui;" (without it $xui silently does nothing):
#   :global xui; $xui help

:global xui do={
  # ---- router settings ----
  :local net "172.17.0.0/24"
  :local prefix "172.17.0."
  :local veth "veth1"
  :local panelIp "172.17.0.2"
  # used only by "install apply" when it has to create things
  :local bridge "dockers"
  :local lastIp 30
  :local ctName "3x-ui"
  :local image "ghcr.io/trafxcloud/3x-ui:3.11.0"
  # public port on the WAN -> port inside the container
  :local panelPub "2053"
  :local panelIn "2053"
  :local subPub "2096"
  :local subIn "2096"
  # install downloads xui-init.sh and xray-template.json from here
  :local repo "https://raw.githubusercontent.com/TrafXCloud/mikrotik-xui/main"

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
    :put "\$xui port add <port> <table> [tcp|udp|both]   (default tcp)"
    :put "\$xui port move <port> <table>"
    :put "\$xui port del <port>"
    :put "\$xui install                   (checklist only, changes nothing)"
    :put "\$xui install apply [password] (creates only the ADD items; panel user trafx, random password if none)"
    :put "\$xui tls                       (panel https status)"
    :put "\$xui tls apply | off           (self-signed https for the panel; restarts the container)"
    :put "\$xui uninstall                 (lists what would be removed, changes nothing)"
    :put "\$xui uninstall apply           (removes everything xui made; panel data is kept)"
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
      :local g ""
      :local gd 1000
      :foreach r in=[/ip route find where routing-table=$t dst-address=0.0.0.0/0 !blackhole] do={
        :local d [/ip route get $r distance]
        :local rg [:tostr [/ip route get $r gateway]]
        :if ([:len $rg] > 0 && $d < $gd) do={ :set gd $d; :set g $rg }
      }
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
    :foreach p in=$protos do={
      :if ([:len [/ip firewall nat find where chain=dstnat dst-port=$port protocol=$p]] > 0) do={ :error ("another dstnat rule already uses " . $p . "/" . $port) }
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
      # srcnat rules in order; xui:hairpin may stand above xui:keep-client-ip
      :local sn ({})
      :foreach r in=[/ip firewall nat find where chain=srcnat !dynamic] do={
        :if ([:tostr [/ip firewall nat get $r comment]] != "xui:hairpin") do={ :set sn ($sn, $r) }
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
      # (172.17.0.x -> router ip:2053). The dstnat rules xui:hairpin-panel/-sub below send it to the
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
          :foreach r in=[/ip firewall nat find where chain=dstnat protocol=tcp dst-port=$pub] do={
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
        :if ([:len $tables] = 0) do={ :put "  2. :global xui; \$xui table add <routing table>      (one per tunnel; the first one also carries the panel and dns)" }
        :if ([:len $portTable] = 0) do={ :put "  3. :global xui; \$xui port add <port> <table>, then create the inbound on that port in the panel" }
        :if ([:len $tables] > 0 && [:len $portTable] > 0) do={ :put "  2. see your tables and ports: :global xui; \$xui list" }
        :return ""
      }
    }
  }

  # ---- tls ----
  # self-signed https for the panel. The router only writes xui-tls.env (on/off and its public ip)
  # into the data folder and restarts the container; xui-init.sh makes the key inside the container,
  # so the key never passes through the router or its log. Subscription stays http.
  :if ($cmd = "tls") do={
    :if ([:len $sub] > 0 && $sub != "apply" && $sub != "off") do={ :error "usage: \$xui tls [apply|off]" }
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
    # on = the certificate is in the data folder; its ip is in tls/panel.ip
    :local cip ""
    :foreach f in=[/file find where name=($dd . "/tls/panel.ip")] do={ :do { :set cip [:tostr [/file get $f contents]] } on-error={} }
    :if ([:len $cip] > 0 && [:pick $cip ([:len $cip] - 1)] = "\n") do={ :set cip [:pick $cip 0 ([:len $cip] - 1)] }
    :local on ([:len [/file find where name=($dd . "/tls/panel.crt")]] > 0)

    :if ([:len $sub] = 0) do={
      :if ($on) do={
        :put ("panel: https://" . $wip . ":" . $panelPub . "  (self-signed certificate for " . $cip . ")")
        :if ($cip != $wip) do={ :put "WARNING: the router ip changed; run :global xui; \$xui tls apply to make a new certificate" }
        :put "to go back to http: :global xui; \$xui tls off"
      } else={
        :put ("panel: http://" . $wip . ":" . $panelPub . "  (no tls: the panel password crosses the internet unencrypted)")
        :put "to turn https on: :global xui; \$xui tls apply"
        :put "  (restarts the container: xui users are cut for about 10 seconds. The subscription port stays http)"
      }
      :return ""
    }

    # xui-init.sh in the data folder may be from before tls: get the current one. Download to a
    # side name first, so a failed or stale (GitHub cache) download does not replace a working one.
    :local isNew do={
      :local ok false
      :foreach f in=[/file find where name=$1] do={ :do { :set ok ([:typeof [:find [/file get $f contents] "xui-tls"]] = "num") } on-error={} }
      :return $ok
    }
    :local initF ($dd . "/xui-init.sh")
    :if (![$isNew $initF]) do={
      :local tmpF ($dd . "/xui-init.sh.new")
      :do { /file remove [find where name=$tmpF] } on-error={}
      :do { :local r [/tool fetch url=($repo . "/xui-init.sh") dst-path=$tmpF as-value] } on-error={}
      :delay 1s
      :local good [$isNew $tmpF]
      :do { /file remove [find where name=$tmpF] } on-error={}
      :if (!$good) do={ :error "could not get the new xui-init.sh from GitHub (no internet, or GitHub still serves an old copy: try again in a few minutes). Nothing was changed." }
      :do { :local r [/tool fetch url=($repo . "/xui-init.sh") dst-path=$initF as-value] } on-error={}
      :delay 1s
      :if (![$isNew $initF]) do={ :error ("could not replace " . $initF . "; nothing else was changed") }
      :put "  DONE  xui-init.sh updated"
    }

    :local envF ($dd . "/xui-tls.env")
    :do { /file remove [find where name=$envF] } on-error={}
    :local body "XUI_TLS=\\\"off\\\"\\n"
    :if ($sub = "apply") do={ :set body ("XUI_TLS=\\\"on\\\"\\nXUI_TLS_IP=\\\"" . $wip . "\\\"\\n") }
    :if (![$run ("/file add name=\"" . $envF . "\" contents=\"" . $body . "\"")]) do={ :error ("could not write " . $envF) }
    :put ("  DONE  " . $envF)

    # restart; xui-init.sh logs "xui-tls: ..." on the way up (only new log lines count)
    :local nLog [:len [/log find where message~"xui-tls: "]]
    :local cn [/container get $c name]
    :put ("        restarting container " . $cn . "...")
    :do { /container stop $c } on-error={}
    :local i 0
    :while ([$ctRunning $c] && $i < 30) do={ :delay 2s; :set i ($i + 1) }
    :if ([$ctRunning $c]) do={ :error ("container " . $cn . " did not stop in 60s; it applies tls on its next start") }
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
        :local ls [/log find where message~"xui-tls: "]
        :if ([:len $ls] > $nLog) do={ :set res [/log get ($ls->([:len $ls] - 1)) message] } else={ :delay 2s }
      }
    }
    :put ("  DONE  container " . $cn . " is running")
    :if ([:len $res] = 0) do={ :error "no xui-tls line in the log; see /log print where message~\"xui-\"" }
    :if ([:typeof [:find $res "could not"]] = "num") do={ :error $res }
    :put ("  OK    " . $res)
    :if ($sub = "apply") do={
      :put ("panel: https://" . $wip . ":" . $panelPub)
      :put "  the browser warns once (self-signed certificate): Advanced, then Proceed / Accept the risk."
      :put "  http:// no longer opens the panel. The subscription port stays http."
    } else={
      :put ("panel: http://" . $wip . ":" . $panelPub)
    }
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
      :if ([:len $ms] > 0) do={ :put ("  KEEP  panel data folder " . $ms . " (to start over with a new login: /file remove \"" . $ms . "\")") }
      :put ("  " . $tag . "container envs and mounts named xui")
      :if ($ap) do={
        :foreach m in={"envs";"mounts"} do={
          :foreach q in={"list";"name"} do={ [$run ("/container " . $m . " remove [find where " . $q . "=xui]")] }
        }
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
    :foreach v in=[/interface veth find where comment="xui:veth"] do={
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
        :if ([:tostr [/interface bridge port get $p comment]] != "xui:veth") do={ :set other ($other + 1) }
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
