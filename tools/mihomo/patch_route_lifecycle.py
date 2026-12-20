from pathlib import Path
import sys


path = Path(sys.argv[1]) / "hub" / "route" / "server.go"
text = path.read_text(encoding="utf-8")

if '"sync"' not in text:
    text = text.replace(
        '\t"runtime/debug"\n',
        '\t"runtime/debug"\n\t"sync"\n',
        1,
    )

globals_old = """\thttpServer *http.Server
\ttlsServer  *http.Server
\tunixServer *http.Server
\tpipeServer *http.Server

\tembedMode = false
"""
globals_new = """\thttpServer *http.Server
\ttlsServer  *http.Server
\tunixServer *http.Server
\tpipeServer *http.Server

\tserverLifecycleMu sync.Mutex
\tserverGeneration  uint64

\tembedMode = false
"""
if globals_old not in text:
    raise SystemExit("route server globals shape not found")
text = text.replace(globals_old, globals_new, 1)

recreate_old = """func ReCreateServer(cfg *Config) {
\tgo start(cfg)
\tgo startTLS(cfg)
\tgo startUnix(cfg)
\tif inbound.SupportNamedPipe {
\t\tgo startPipe(cfg)
\t}
}
"""
recreate_new = """func ReCreateServer(cfg *Config) {
\tserverLifecycleMu.Lock()
\tserverGeneration++
\tgeneration := serverGeneration
\tserverLifecycleMu.Unlock()

\tgo start(cfg, generation)
\tgo startTLS(cfg, generation)
\tgo startUnix(cfg, generation)
\tif inbound.SupportNamedPipe {
\t\tgo startPipe(cfg, generation)
\t}
}

func serverGenerationCurrent(generation uint64) bool {
\tserverLifecycleMu.Lock()
\tdefer serverLifecycleMu.Unlock()
\treturn generation == serverGeneration
}

func replaceServer(slot **http.Server) *http.Server {
\tserverLifecycleMu.Lock()
\tprevious := *slot
\t*slot = nil
\tserverLifecycleMu.Unlock()
\treturn previous
}

func assignServer(slot **http.Server, generation uint64, server *http.Server) bool {
\tserverLifecycleMu.Lock()
\tdefer serverLifecycleMu.Unlock()
\tif generation != serverGeneration {
\t\treturn false
\t}
\t*slot = server
\treturn true
}

func clearServer(slot **http.Server, server *http.Server) {
\tserverLifecycleMu.Lock()
\tif *slot == server {
\t\t*slot = nil
\t}
\tserverLifecycleMu.Unlock()
}

func stopEmbedServers() {
\tserverLifecycleMu.Lock()
\tserverGeneration++
\tservers := []*http.Server{httpServer, tlsServer, unixServer, pipeServer}
\thttpServer = nil
\ttlsServer = nil
\tunixServer = nil
\tpipeServer = nil
\tserverLifecycleMu.Unlock()

\tfor _, server := range servers {
\t\tif server != nil {
\t\t\t_ = server.Close()
\t\t}
\t}
}
"""
if recreate_old not in text:
    raise SystemExit("ReCreateServer shape not found")
text = text.replace(recreate_old, recreate_new, 1)

replacements = {
    """func start(cfg *Config) {
\t// first stop existing server
\tif httpServer != nil {
\t\t_ = httpServer.Close()
\t\thttpServer = nil
\t}
""": """func start(cfg *Config, generation uint64) {
\t// first stop existing server
\tif previous := replaceServer(&httpServer); previous != nil {
\t\t_ = previous.Close()
\t}
\tif !serverGenerationCurrent(generation) {
\t\treturn
\t}
""",
    """func startTLS(cfg *Config) {
\t// first stop existing server
\tif tlsServer != nil {
\t\t_ = tlsServer.Close()
\t\ttlsServer = nil
\t}
""": """func startTLS(cfg *Config, generation uint64) {
\t// first stop existing server
\tif previous := replaceServer(&tlsServer); previous != nil {
\t\t_ = previous.Close()
\t}
\tif !serverGenerationCurrent(generation) {
\t\treturn
\t}
""",
    """func startUnix(cfg *Config) {
\t// first stop existing server
\tif unixServer != nil {
\t\t_ = unixServer.Close()
\t\tunixServer = nil
\t}
""": """func startUnix(cfg *Config, generation uint64) {
\t// first stop existing server
\tif previous := replaceServer(&unixServer); previous != nil {
\t\t_ = previous.Close()
\t}
\tif !serverGenerationCurrent(generation) {
\t\treturn
\t}
""",
    """func startPipe(cfg *Config) {
\t// first stop existing server
\tif pipeServer != nil {
\t\t_ = pipeServer.Close()
\t\tpipeServer = nil
\t}
""": """func startPipe(cfg *Config, generation uint64) {
\t// first stop existing server
\tif previous := replaceServer(&pipeServer); previous != nil {
\t\t_ = previous.Close()
\t}
\tif !serverGenerationCurrent(generation) {
\t\treturn
\t}
""",
}
for old, new in replacements.items():
    if old not in text:
        raise SystemExit("route start function shape not found")
    text = text.replace(old, new, 1)

assignments = {
    """\t\thttpServer = server
\t\tif err = server.Serve(l); err != nil {
\t\t\tlog.Errorln("External controller serve error: %s", err)
\t\t}
""": """\t\tif !assignServer(&httpServer, generation, server) {
\t\t\t_ = server.Close()
\t\t\t_ = l.Close()
\t\t\treturn
\t\t}
\t\tif err = server.Serve(l); err != nil {
\t\t\tlog.Errorln("External controller serve error: %s", err)
\t\t}
\t\tclearServer(&httpServer, server)
""",
    """\t\ttlsServer = server
\t\tif err = server.Serve(tls.NewListener(l, tlsConfig)); err != nil {
\t\t\tlog.Errorln("External controller tls serve error: %s", err)
\t\t}
""": """\t\tif !assignServer(&tlsServer, generation, server) {
\t\t\t_ = server.Close()
\t\t\t_ = l.Close()
\t\t\treturn
\t\t}
\t\tif err = server.Serve(tls.NewListener(l, tlsConfig)); err != nil {
\t\t\tlog.Errorln("External controller tls serve error: %s", err)
\t\t}
\t\tclearServer(&tlsServer, server)
""",
    """\t\tunixServer = server
\t\tif err = server.Serve(l); err != nil {
\t\t\tlog.Errorln("External controller unix serve error: %s", err)
\t\t}
""": """\t\tif !assignServer(&unixServer, generation, server) {
\t\t\t_ = server.Close()
\t\t\t_ = l.Close()
\t\t\treturn
\t\t}
\t\tif err = server.Serve(l); err != nil {
\t\t\tlog.Errorln("External controller unix serve error: %s", err)
\t\t}
\t\tclearServer(&unixServer, server)
""",
    """\t\tpipeServer = server
\t\tif err = server.Serve(l); err != nil {
\t\t\tlog.Errorln("External controller pipe serve error: %s", err)
\t\t}
""": """\t\tif !assignServer(&pipeServer, generation, server) {
\t\t\t_ = server.Close()
\t\t\t_ = l.Close()
\t\t\treturn
\t\t}
\t\tif err = server.Serve(l); err != nil {
\t\t\tlog.Errorln("External controller pipe serve error: %s", err)
\t\t}
\t\tclearServer(&pipeServer, server)
""",
}
for old, new in assignments.items():
    if old not in text:
        raise SystemExit("route server assignment shape not found")
    text = text.replace(old, new, 1)

path.write_text(text, encoding="utf-8")
