#!/bin/sh
# The web page, built fresh by this script on every visit.
# Use shell built-ins only: starting a program (cat, grep...) takes about half a second.

read up _ < /proc/uptime
up=${up%.*}    # whole seconds
read load1 load5 load15 _ < /proc/loadavg
{ read _ mem_total _; read _ mem_free _; } < /proc/meminfo
read _ _ kernel _ < /proc/version
while read key value; do
    [ "$key" = BogoMips: ] && bogomips=$value
done < /proc/cpuinfo

# The blank line ends the HTTP headers
echo "Content-Type: text/html
Cache-Control: no-store

<!DOCTYPE html>
<html lang='en'>
<head>
<title>Mackerel 68k</title>
<meta name='viewport' content='width=device-width'>
<style>
:root { color-scheme: light dark; }
body { max-width: 42em; margin: 2em auto; padding: 0 1em; font: 16px/1.5 monospace; }
</style>
</head>
<body>
<h1>Mackerel 68k</h1>
<p>Hello from Mackerel!</p>
<pre>
Load      $load1 $load5 $load15
Memory    $((mem_total - mem_free)) of $mem_total KB used
Uptime    $((up / 86400))d $((up / 3600 % 24))h $((up / 60 % 60))m $((up % 60))s
Kernel    $kernel
BogoMIPS  $bogomips
</pre>
<h2>About Mackerel</h2>
<p>Mackerel is a family of homebrew computers built around the Motorola 68000
line of processors. The boards, logic, bootloader and Linux port are all open
source:</p>
<p><a href='https://github.com/crmaykish/mackerel-68k'>https://github.com/crmaykish/mackerel-68k</a></p>
<p>This page is served by BusyBox httpd and a small shell script.</p>
</body>
</html>"
