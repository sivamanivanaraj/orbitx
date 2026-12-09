package models

import "testing"

func TestSignalingPeerIncludesInternetGatewayCapability(t *testing.T) {
	peer := SignalingPeer{InternetGateway: true}
	if got := peer.ToMap()["internetGateway"]; got != true {
		t.Fatalf("internetGateway = %v, want true", got)
	}
}
