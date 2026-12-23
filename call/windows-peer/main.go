package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"os/signal"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/pion/webrtc/v4"
	gip "github.com/sivamanivanaraj/orbitx/ipc/cobra-ipc"
)

const (
	testClientName = "orbitx-call-test"
	defaultToken   = "orbitx-call-test-debug-only"
	callStreamID   = uint32(1)
)

func main() {
	address := flag.String("cobra", "192.168.43.1:45832", "Android Cobra API hotspot address")
	token := flag.String("token", defaultToken, "debug-only Cobra API test token")
	duration := flag.Duration("duration", 2*time.Minute, "maximum call test duration")
	flag.Parse()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	if err := run(ctx, *address, *token, *duration); err != nil {
		log.Fatal(err)
	}
}

func run(ctx context.Context, address, token string, duration time.Duration) error {
	if token == "" {
		return errors.New("test token cannot be empty")
	}
	dialer := net.Dialer{Timeout: 8 * time.Second}
	conn, err := dialer.DialContext(ctx, "tcp", address)
	if err != nil {
		return fmt.Errorf("connect to Cobra API at %s: %w", address, err)
	}
	client, err := gip.New(conn)
	if err != nil {
		_ = conn.Close()
		return err
	}
	defer client.Close()

	if err := client.Write(&gip.CobraPayload{
		Type:      gip.MsgHello,
		RequestID: 1,
		JSON: gip.Hello{
			Client:        testClientName,
			ClientVersion: "debug-test",
			Capabilities:  []string{"call"},
			AuthToken:     token,
		},
	}); err != nil {
		return fmt.Errorf("send GIP hello: %w", err)
	}
	welcomePacket, err := client.Read()
	if err != nil {
		return fmt.Errorf("read Cobra API welcome: %w", err)
	}
	if welcomePacket.Type != gip.MsgWelcome || welcomePacket.RequestID != 1 {
		return fmt.Errorf("expected GIP Welcome, received message %#x", welcomePacket.Type)
	}
	var welcome gip.Welcome
	if err := welcomePacket.DecodeJSON(&welcome); err != nil {
		return fmt.Errorf("decode Cobra API welcome: %w (payload: %s)", err, welcomePacket.Data)
	}
	if len(welcome.ICEServers) == 0 {
		return errors.New("Cobra API did not provide STUN configuration")
	}
	log.Printf("Authenticated to %s; STUN servers: %v", welcome.Server, welcome.ICEServers)

	callID, err := newCallID()
	if err != nil {
		return err
	}
	var iceServers []webrtc.ICEServer
	for _, server := range welcome.ICEServers {
		iceServers = append(iceServers, webrtc.ICEServer{
			URLs:       server.URLs,
			Username:   server.Username,
			Credential: server.Credential,
		})
	}
	peer, err := webrtc.NewPeerConnection(webrtc.Configuration{ICEServers: iceServers})
	if err != nil {
		return fmt.Errorf("create WebRTC peer connection: %w", err)
	}
	defer peer.Close()

	if _, err := peer.AddTransceiverFromKind(
		webrtc.RTPCodecTypeAudio,
		webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly},
	); err != nil {
		return fmt.Errorf("add audio receiver: %w", err)
	}
	if _, err := peer.AddTransceiverFromKind(
		webrtc.RTPCodecTypeVideo,
		webrtc.RTPTransceiverInit{Direction: webrtc.RTPTransceiverDirectionRecvonly},
	); err != nil {
		return fmt.Errorf("add video receiver: %w", err)
	}

	var audioPackets atomic.Uint64
	var videoPackets atomic.Uint64
	peer.OnTrack(func(track *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		log.Printf("Remote %s track received: codec=%s stream=%s track=%s",
			track.Kind(), track.Codec().MimeType, track.StreamID(), track.ID())
		go countTrackPackets(track, &audioPackets, &videoPackets)
	})

	connected := make(chan struct{})
	var connectedOnce sync.Once
	peer.OnICEConnectionStateChange(func(state webrtc.ICEConnectionState) {
		log.Printf("WebRTC ICE state: %s", state)
		if state == webrtc.ICEConnectionStateConnected || state == webrtc.ICEConnectionStateCompleted {
			connectedOnce.Do(func() { close(connected) })
		}
	})
	peer.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		log.Printf("WebRTC peer state: %s", state)
	})

	offer, err := peer.CreateOffer(nil)
	if err != nil {
		return fmt.Errorf("create WebRTC offer: %w", err)
	}
	gatheringComplete := webrtc.GatheringCompletePromise(peer)
	if err := peer.SetLocalDescription(offer); err != nil {
		return fmt.Errorf("set WebRTC local offer: %w", err)
	}

	gatherTimer := time.NewTimer(25 * time.Second)
	select {
	case <-gatheringComplete:
		if !gatherTimer.Stop() {
			select {
			case <-gatherTimer.C:
			default:
			}
		}
	case <-gatherTimer.C:
		return errors.New("timed out gathering local ICE candidates")
	case <-ctx.Done():
		return ctx.Err()
	}
	localDescription := peer.LocalDescription()
	if localDescription == nil || localDescription.SDP == "" {
		return errors.New("WebRTC produced an empty local offer")
	}
	if err := client.Write(&gip.CobraPayload{
		Type:     gip.MsgCall,
		StreamID: callStreamID,
		JSON: gip.CallSignal{
			CallID:  callID,
			Action:  "offer",
			SDPType: localDescription.Type.String(),
			SDP:     localDescription.SDP,
		},
	}); err != nil {
		return fmt.Errorf("send call offer: %w", err)
	}
	log.Printf("Call %s offered to the Android call picker; accept it on the phone.", callID)

	readErrors := make(chan error, 1)
	go readCallSignals(client, peer, callID, readErrors)
	timeout := time.NewTimer(duration)
	defer timeout.Stop()
	select {
	case <-connected:
		log.Print("PROOF: direct WebRTC ICE connection established.")
		select {
		case <-ctx.Done():
			return nil
		case <-timeout.C:
			log.Printf("PROOF: call ended after %s; received %d audio RTP packets and %d video RTP packets.",
				duration, audioPackets.Load(), videoPackets.Load())
			return nil
		case err := <-readErrors:
			return err
		}
	case err := <-readErrors:
		return err
	case <-timeout.C:
		return fmt.Errorf("no WebRTC connection within %s; received %d audio and %d video RTP packets",
			duration, audioPackets.Load(), videoPackets.Load())
	case <-ctx.Done():
		return nil
	}
}

func readCallSignals(
	client *gip.Cobra,
	peer *webrtc.PeerConnection,
	callID string,
	readErrors chan<- error,
) {
	remoteDescriptionSet := false
	pendingCandidates := make([]webrtc.ICECandidateInit, 0)
	for {
		packet, err := client.Read()
		if err != nil {
			readErrors <- fmt.Errorf("read GIP call signaling: %w", err)
			return
		}
		switch packet.Type {
		case gip.MsgCallAnswer:
			var answer gip.CallAnswer
			if err := packet.DecodeJSON(&answer); err != nil {
				readErrors <- fmt.Errorf("decode call answer: %w", err)
				return
			}
			if answer.CallID != callID {
				if err := acknowledge(client, packet); err != nil {
					readErrors <- err
					return
				}
				continue
			}
			switch answer.Action {
			case "answer":
				if remoteDescriptionSet {
					continue
				}
				if err := peer.SetRemoteDescription(
					webrtc.SessionDescription{Type: webrtc.NewSDPType(answer.SDPType), SDP: answer.SDP},
				); err != nil {
					readErrors <- fmt.Errorf("set remote WebRTC answer: %w", err)
					return
				}
				remoteDescriptionSet = true
				for _, candidate := range pendingCandidates {
					if err := peer.AddICECandidate(candidate); err != nil {
						readErrors <- fmt.Errorf("add queued ICE candidate: %w", err)
						return
					}
				}
				pendingCandidates = nil
				log.Print("Received WebRTC answer from Flutter.")
			case "candidate":
				candidate := candidateFromAnswer(answer)
				if remoteDescriptionSet {
					if err := peer.AddICECandidate(candidate); err != nil {
						readErrors <- fmt.Errorf("add remote ICE candidate: %w", err)
						return
					}
				} else {
					pendingCandidates = append(pendingCandidates, candidate)
				}
			case "decline":
				if err := acknowledge(client, packet); err != nil {
					readErrors <- err
					return
				}
				readErrors <- errors.New("the Android call picker declined the call")
				return
			case "hangup":
				if err := acknowledge(client, packet); err != nil {
					readErrors <- err
					return
				}
				readErrors <- errors.New("the Android caller ended the call")
				return
			}
			if err := acknowledge(client, packet); err != nil {
				readErrors <- err
				return
			}
		case gip.MsgError:
			var payload gip.ErrorPayload
			if err := packet.DecodeJSON(&payload); err == nil {
				readErrors <- fmt.Errorf("Cobra API error %s: %s", payload.Code, payload.Message)
			} else {
				readErrors <- fmt.Errorf("Cobra API error: %s", packet.Data)
			}
			return
		case gip.MsgResponse:
			if packet.RequestID != 0 {
				if err := client.Write(&gip.CobraPayload{
					Type:      gip.MsgResponse,
					Flags:     gip.FlagResponse,
					StreamID:  packet.StreamID,
					RequestID: packet.RequestID,
					JSON:      map[string]bool{"accepted": true},
				}); err != nil {
					readErrors <- fmt.Errorf("acknowledge GIP call signal: %w", err)
					return
				}
			}
		}

	}
}

func acknowledge(client *gip.Cobra, packet *gip.CobraPayload) error {
	if packet.RequestID == 0 {
		return nil
	}
	return client.Write(&gip.CobraPayload{
		Type:      gip.MsgResponse,
		Flags:     gip.FlagResponse,
		StreamID:  packet.StreamID,
		RequestID: packet.RequestID,
		JSON:      map[string]bool{"accepted": true},
	})
}

func candidateFromAnswer(answer gip.CallAnswer) webrtc.ICECandidateInit {
	var mid *string
	if answer.SDPMid != "" {
		mid = &answer.SDPMid
	}
	return webrtc.ICECandidateInit{
		Candidate:     answer.Candidate,
		SDPMid:        mid,
		SDPMLineIndex: answer.SDPMLineIndex,
	}
}

func countTrackPackets(
	track *webrtc.TrackRemote,
	audioPackets, videoPackets *atomic.Uint64,
) {
	for {
		if _, _, err := track.ReadRTP(); err != nil {
			return
		}
		var count uint64
		if track.Kind() == webrtc.RTPCodecTypeAudio {
			count = audioPackets.Add(1)
		} else {
			count = videoPackets.Add(1)
		}
		if count == 1 || count%100 == 0 {
			log.Printf("PROOF: received %d %s RTP packets from Flutter.",
				count, track.Kind())
		}
	}
}

func newCallID() (string, error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("create call ID: %w", err)
	}
	return hex.EncodeToString(raw[:]), nil
}
