package route

// StopEmbedServer invalidates in-flight controller starts and synchronously
// closes every external-controller listener created by ReCreateServer.
func StopEmbedServer() {
	stopEmbedServers()
}
