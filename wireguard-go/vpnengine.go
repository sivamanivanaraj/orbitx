package main

/*
#cgo LDFLAGS: -llog
#include <stdlib.h>
#include <jni.h>
#include <android/log.h>

static void OrbitXLog(int priority, const char* message) {
	__android_log_write(priority, "OrbitXGo", message);
}

static JavaVM* vpn_jvm = NULL;
static jclass home_vpn_service_class = NULL;

static const char* GetStringUTFCharsC(JNIEnv *env, jstring str) {
	if (str == NULL) return NULL;
	return (*env)->GetStringUTFChars(env, str, NULL);
}

static void ReleaseStringUTFCharsC(JNIEnv *env, jstring str, const char* chars) {
	if (str == NULL || chars == NULL) return;
	(*env)->ReleaseStringUTFChars(env, str, chars);
}

static void SaveJavaVMAndServiceClass(JNIEnv *env) {
	if (env == NULL) return;
	(*env)->GetJavaVM(env, &vpn_jvm);
	if (home_vpn_service_class != NULL) return;

	jclass local = (*env)->FindClass(env, "com/shiva2232/orbitx/HomeVpnService");
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionClear(env);
		return;
	}
	if (local == NULL) return;

	home_vpn_service_class = (*env)->NewGlobalRef(env, local);
	(*env)->DeleteLocalRef(env, local);
}

static int ProtectSocketFdC(int fd) {
	if (vpn_jvm == NULL || home_vpn_service_class == NULL) return 0;
	JNIEnv *env = NULL;
	int shouldDetach = 0;
	jint envRes = (*vpn_jvm)->GetEnv(vpn_jvm, (void**)&env, JNI_VERSION_1_6);
	if (envRes == JNI_EDETACHED) {
		if ((*vpn_jvm)->AttachCurrentThread(vpn_jvm, &env, NULL) != JNI_OK) return 0;
		shouldDetach = 1;
	} else if (envRes != JNI_OK) {
		return 0;
	}

	jmethodID method = (*env)->GetStaticMethodID(env, home_vpn_service_class, "protectSocketFromNative", "(I)Z");
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionClear(env);
		if (shouldDetach) (*vpn_jvm)->DetachCurrentThread(vpn_jvm);
		return 0;
	}
	if (method == NULL) {
		if (shouldDetach) (*vpn_jvm)->DetachCurrentThread(vpn_jvm);
		return 0;
	}

	jboolean protected = (*env)->CallStaticBooleanMethod(env, home_vpn_service_class, method, (jint)fd);
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionClear(env);
		protected = JNI_FALSE;
	}

	if (shouldDetach) (*vpn_jvm)->DetachCurrentThread(vpn_jvm);
	return protected == JNI_TRUE ? 1 : 0;
}

static jstring NewStringUTFCharsC(JNIEnv *env, const char* value) {
	if (env == NULL || value == NULL) return NULL;
	return (*env)->NewStringUTF(env, value);
}
*/
import "C"

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/crypto/curve25519"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun"
)

var (
	mu                sync.Mutex
	engineMu          sync.Mutex
	endpointPublishMu sync.Mutex
	tunFd             int
	wgDevice          *device.Device
	cancelFn          context.CancelFunc
	status            = map[string]interface{}{
		"state": "DISCONNECTED",
		"stage": "stopped",
	}
	firebaseDB      = "https://orbitx-os-default-rtdb.asia-southeast1.firebasedatabase.app"
	stunBind        *conn.StdNetBind
	stunAddr        *net.UDPAddr
	stunServer      = "stun.l.google.com:19302"
	peerUpdateCh    = make(chan struct{}, 1)
	forceStunCh     = make(chan struct{}, 1)
	internetMode    bool
	internetGateway bool
	localRole       string
	engineCtx       context.Context
	enginePair      string
	engineRole      string
	enginePublicKey string

	privateKey   [32]byte
	publicKey    [32]byte
	presharedKey [32]byte
)

type androidLogWriter struct{}

func (androidLogWriter) Write(message []byte) (int, error) {
	line := strings.TrimRight(string(message), "\r\n")
	if line != "" {
		logToAndroid(C.ANDROID_LOG_INFO, line)
	}
	return len(message), nil
}

func logToAndroid(priority C.int, message string) {
	value := C.CString(message)
	defer C.free(unsafe.Pointer(value))
	C.OrbitXLog(priority, value)
}

func init() {
	log.SetFlags(0)
	log.SetOutput(androidLogWriter{})
	// Register socket protector to ensure Go network traffic bypasses the VPN tunnel
	conn.RegisterControlFn(func(network, address string, c syscall.RawConn) error {
		return c.Control(func(fd uintptr) {
			C.ProtectSocketFdC(C.int(fd))
		})
	})
}

//export SubmitTunFd
func SubmitTunFd(fd C.int) C.int {
	engineMu.Lock()
	defer engineMu.Unlock()

	mu.Lock()
	defer mu.Unlock()
	tunFd = int(fd)
	status["state"] = "TUN_READY"
	status["stage"] = "tun_ready"
	status["lastError"] = ""
	return 0
}

//export Java_com_shiva2232_orbitx_VpnBridge_submitTunFd
func Java_com_shiva2232_orbitx_VpnBridge_submitTunFd(env *C.JNIEnv, clazz C.jclass, fd C.jint) C.jint {
	C.SaveJavaVMAndServiceClass(env)
	return SubmitTunFd(fd)
}

//export Java_com_shiva2232_orbitx_VpnBridge_startEngine
func Java_com_shiva2232_orbitx_VpnBridge_startEngine(env *C.JNIEnv, clazz C.jclass, cpair C.jstring, crole C.jstring, csecret C.jstring, cinternetMode C.jboolean, cinternetGateway C.jboolean) C.jint {
	C.SaveJavaVMAndServiceClass(env)
	p := C.GetStringUTFCharsC(env, cpair)
	r := C.GetStringUTFCharsC(env, crole)
	s := C.GetStringUTFCharsC(env, csecret)

	pair := C.GoString(p)
	role := C.GoString(r)
	secret := C.GoString(s)

	C.ReleaseStringUTFCharsC(env, cpair, p)
	C.ReleaseStringUTFCharsC(env, crole, r)
	C.ReleaseStringUTFCharsC(env, csecret, s)

	return StartEngineWithOptions(C.CString(pair), C.CString(role), C.CString(secret), cinternetMode == C.JNI_TRUE, cinternetGateway == C.JNI_TRUE)
}

//export Java_com_shiva2232_orbitx_VpnBridge_setInternetGateway
func Java_com_shiva2232_orbitx_VpnBridge_setInternetGateway(env *C.JNIEnv, clazz C.jclass, enabled C.jboolean) C.jint {
	return SetInternetGateway(enabled == C.JNI_TRUE)
}

//export Java_com_shiva2232_orbitx_VpnBridge_stopEngine
func Java_com_shiva2232_orbitx_VpnBridge_stopEngine(env *C.JNIEnv, clazz C.jclass) C.jint {
	return StopEngine()
}

//export Java_com_shiva2232_orbitx_VpnBridge_getStatusJSON
func Java_com_shiva2232_orbitx_VpnBridge_getStatusJSON(env *C.JNIEnv, clazz C.jclass) C.jstring {
	value := C.CString(statusJSON())
	defer C.free(unsafe.Pointer(value))
	return C.NewStringUTFCharsC(env, value)
}

//export StartEngine
func StartEngine(cpair *C.char, crole *C.char, csecret *C.char) C.int {
	return StartEngineWithOptions(cpair, crole, csecret, false, false)
}

func StartEngineWithOptions(cpair *C.char, crole *C.char, csecret *C.char, usePeerAsInternetGateway, advertiseInternetGateway bool) C.int {
	engineMu.Lock()
	defer engineMu.Unlock()

	pair := C.GoString(cpair)
	role := C.GoString(crole)
	secret := C.GoString(csecret)
	C.free(unsafe.Pointer(cpair))
	C.free(unsafe.Pointer(crole))
	if csecret != nil {
		C.free(unsafe.Pointer(csecret))
	}
	if pair == "" || secret == "" {
		recordError("configuration", fmt.Errorf("pairing hash and pre-shared secret are required"), "")
		return -1
	}
	deriveIdentity(pair, role, secret)
	localPublicKey := base64.StdEncoding.EncodeToString(publicKey[:])
	internetMode = usePeerAsInternetGateway
	internetGateway = advertiseInternetGateway
	localRole = normalizeRole(role)

	mu.Lock()
	if tunFd <= 0 {
		mu.Unlock()
		recordError("tun", fmt.Errorf("VPN service did not provide a TUN descriptor"), "")
		return -2
	}
	if cancelFn != nil {
		cancelFn()
	}
	var ctx context.Context
	ctx, cancelFn = context.WithCancel(context.Background())
	engineCtx = ctx
	enginePair = pair
	engineRole = role
	enginePublicKey = localPublicKey
	mu.Unlock()

	// Android's VpnService has already created and configured this TUN file
	// descriptor. CreateTUNFromFile starts a NETLINK_ROUTE monitor, which an
	// unprivileged Android app is not allowed to bind, preventing the engine
	// from ever reaching its Firebase bootstrap publish.
	tunDev, _, err := tun.CreateUnmonitoredTUNFromFD(tunFd)
	if err != nil {
		recordError("create_tun", err, "")
		return -3
	}

	bind := conn.NewDefaultBind()
	stdBind, ok := bind.(*conn.StdNetBind)
	if !ok {
		tunDev.Close()
		recordError("udp_bind", fmt.Errorf("default bind is not a UDP bind"), "")
		return -4
	}
	logger := &device.Logger{
		Verbosef: func(format string, args ...any) {
			logToAndroid(C.ANDROID_LOG_DEBUG, fmt.Sprintf("WireGuard: "+format, args...))
		},
		Errorf: func(format string, args ...any) {
			logToAndroid(C.ANDROID_LOG_ERROR, fmt.Sprintf("WireGuard: "+format, args...))
		},
	}
	wgDev := device.NewDevice(tunDev, bind, logger)
	var restartOnce sync.Once
	wgDev.UnknownPacketHandler = func(_ conn.Endpoint) {
		restartOnce.Do(func() {
			log.Printf("[vpnengine] Unknown UDP packet detected; requesting Android VPN restart")
			updateStatus(map[string]interface{}{"restartRequested": true})
		})
	}

	mu.Lock()
	wgDevice = wgDev
	stunBind = stdBind
	status["state"] = "CONNECTING"
	status["stage"] = "starting_wireguard"
	status["lastError"] = ""
	status["restartRequested"] = false
	status["peerEndpointReady"] = false
	status["peerFeedConnected"] = false
	status["internetMode"] = internetMode
	status["internetGateway"] = internetGateway
	status["peerInternetGateway"] = false
	status["gatewayUnavailable"] = false
	status["localEndpointState"] = "waiting"
	status["stunState"] = "resolving"
	delete(status, "peerIp")
	delete(status, "peerPort")
	delete(status, "peerPublicKey")
	delete(status, "publicIp")
	delete(status, "publicPort")
	mu.Unlock()

	log.Printf("[vpnengine] TUN attached; initializing WireGuard")
	if err := wgDev.IpcSet("listen_port=0\n"); err != nil {
		recordError("wireguard_configure", err, "")
		wgDev.Close()
		return -5
	}
	if err := wgDev.Up(); err != nil {
		recordError("wireguard_start", err, "")
		wgDev.Close()
		return -6
	}
	updateStatus(map[string]interface{}{"stage": "discovering_endpoint", "lastError": ""})
	log.Printf("[vpnengine] WireGuard is up; discovering public endpoint and waiting for peer")

	stdBind.OnStunPacket = func(packet []byte, _ *net.UDPAddr) {
		if ip, port, err := parseStunResponse(packet); err == nil {
			updateLocalEndpoint(ctx, pair, role, ip, port, localPublicKey)
		} else {
			log.Printf("[vpnengine] Could not parse STUN response: %v", err)
		}
	}
	if addr, err := net.ResolveUDPAddr("udp", stunServer); err == nil {
		stunAddr = addr
		updateStatus(map[string]interface{}{"stunState": "ready"})
	} else {
		updateStatus(map[string]interface{}{"stunState": "resolve_failed"})
		recordError("stun_resolve", err, "")
	}

	go heartbeatLoop(ctx, pair, role)
	go listenPeerEndpoint(ctx, pair, oppositeRole(role))
	go monitorHandshake(ctx, wgDev)

	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case <-peerUpdateCh:
				mu.Lock()
				pip, _ := status["peerIp"].(string)
				pport, _ := status["peerPort"].(int)
				pubKeyB64, _ := status["peerPublicKey"].(string)
				mu.Unlock()

				if pip != "" && pport > 0 && pubKeyB64 != "" {
					applyWireGuardConfig(wgDev, pip, pport, pubKeyB64, internetMode, localRole)
				}
			}
		}
	}()

	return 0
}

func SetInternetGateway(enabled bool) C.int {
	engineMu.Lock()
	defer engineMu.Unlock()
	endpointPublishMu.Lock()
	defer endpointPublishMu.Unlock()

	mu.Lock()
	if cancelFn == nil {
		mu.Unlock()
		return -1
	}
	internetGateway = enabled
	status["internetGateway"] = enabled
	ctx := engineCtx
	pair := enginePair
	role := engineRole
	publicKey := enginePublicKey
	ip, _ := status["publicIp"].(string)
	port, _ := status["publicPort"].(int)
	mu.Unlock()

	if ip == "" || port <= 0 {
		if enabled {
			return -2
		}
		writeCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if err := patchPeerData(writeCtx, pair, role, map[string]interface{}{"internetGateway": false}); err != nil {
			return -3
		}
		return 0
	}
	writeCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if err := writeEndpointToFirebase(writeCtx, pair, role, ip, port, publicKey, enabled); err != nil {
		return -3
	}
	return 0
}

func applyWireGuardConfig(dev *device.Device, ip string, port int, pubKeyB64 string, useInternetGateway bool, role string) {
	pubKeyBytes, err := base64.StdEncoding.DecodeString(pubKeyB64)
	if err != nil || len(pubKeyBytes) != 32 {
		recordError("peer_key", fmt.Errorf("peer public key is not valid base64"), "")
		return
	}

	pubKeyHex := hex.EncodeToString(pubKeyBytes)
	privKeyHex := hex.EncodeToString(privateKey[:])
	pskHex := hex.EncodeToString(derivePresharedKey())

	allowedIPs := peerAllowedIPs(useInternetGateway, role)
	uapi := fmt.Sprintf("private_key=%s\nreplace_peers=true\npublic_key=%s\npreshared_key=%s\nendpoint=%s:%d\nreplace_allowed_ips=true\n%spersistent_keepalive_interval=15\n",
		privKeyHex, pubKeyHex, pskHex, ip, port, allowedIPs)

	if err := dev.IpcSet(uapi); err != nil {
		recordError("peer_configure", err, "")
	} else {
		updateStatus(map[string]interface{}{
			"state":             "CONNECTING",
			"stage":             "waiting_for_handshake",
			"peerEndpointReady": true,
			"peerIp":            ip,
			"peerPort":          port,
			"lastError":         "",
		})
		log.Printf("[vpnengine] Applied peer configuration: %s:%d; waiting for handshake", ip, port)
	}
}

func peerAllowedIPs(useInternetGateway bool, role string) string {
	if useInternetGateway {
		return "allowed_ip=0.0.0.0/0\n"
	}
	if normalizeRole(role) == "master" {
		return "allowed_ip=10.70.70.251/32\n"
	}
	return "allowed_ip=10.70.70.250/32\n"
}

func monitorHandshake(ctx context.Context, dev *device.Device) {
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	wasConnected := false

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}

		uapi, err := dev.IpcGet()
		if err != nil {
			if ctx.Err() == nil {
				log.Printf("[vpnengine] Failed to read WireGuard handshake status: %v", err)
			}
			continue
		}

		lastHandshake := parseLastHandshake(uapi)
		state := "CONNECTING"
		lastHandshakeMs := int64(0)
		if !lastHandshake.IsZero() {
			age := time.Since(lastHandshake)
			lastHandshakeMs = lastHandshake.UnixMilli()
			if age >= 0 && age < device.RejectAfterTime {
				state = "CONNECTED"
			}
		}
		mu.Lock()
		peerEndpointReady, _ := status["peerEndpointReady"].(bool)
		gatewayUnavailable, _ := status["gatewayUnavailable"].(bool)
		mu.Unlock()
		stage := "waiting_for_peer"
		if peerEndpointReady {
			stage = "waiting_for_handshake"
		}
		if gatewayUnavailable {
			state = "ERROR"
			stage = "gateway_unavailable"
		}
		if state == "CONNECTED" {
			stage = "connected"
			if !wasConnected {
				log.Printf("[vpnengine] WireGuard peer handshake established")
			}
		} else if wasConnected {
			log.Printf("[vpnengine] WireGuard peer handshake expired; waiting for peer")
		}
		wasConnected = state == "CONNECTED"
		updateStatus(map[string]interface{}{
			"state":           state,
			"stage":           stage,
			"lastHandshakeMs": lastHandshakeMs,
		})
	}
}

func parseLastHandshake(uapi string) time.Time {
	var seconds, nanoseconds int64
	for _, line := range strings.Split(uapi, "\n") {
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		switch key {
		case "last_handshake_time_sec":
			seconds, _ = strconv.ParseInt(value, 10, 64)
		case "last_handshake_time_nsec":
			nanoseconds, _ = strconv.ParseInt(value, 10, 64)
			if seconds > 0 {
				return time.Unix(seconds, nanoseconds)
			}
		}
	}
	return time.Time{}
}

func writeEndpointToFirebase(ctx context.Context, hash, role, ip string, port int, peerPublicKey string, advertiseInternetGateway bool) error {
	url := fmt.Sprintf("%s/pairings/%s/%s.json", firebaseDB, hash, normalizeRole(role))
	payload := map[string]interface{}{
		"publicIp":           ip,
		"publicPort":         port,
		"wireguardPublicKey": peerPublicKey,
		"updatedAt":          time.Now().UnixMilli(),
		"online":             true,
		"internetGateway":    advertiseInternetGateway,
	}
	b, _ := json.Marshal(payload)

	req, err := http.NewRequestWithContext(ctx, http.MethodPut, url, bytes.NewReader(b))
	if err != nil {
		recordError("endpoint_publish", err, hash)
		return err
	}
	req.Header.Set("Content-Type", "application/json")

	client := protectedHTTPClient(10 * time.Second)
	resp, err := client.Do(req)
	if err != nil {
		recordError("endpoint_publish", err, hash)
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode < http.StatusOK || resp.StatusCode >= http.StatusMultipleChoices {
		err := fmt.Errorf("Firebase returned HTTP %s", resp.Status)
		recordError("endpoint_publish", err, hash)
		return err
	}
	updateStatus(map[string]interface{}{"localEndpointState": "published", "lastError": ""})
	log.Printf("[vpnengine] Firebase Updated for %s: %s:%d", role, ip, port)
	return nil
}

func patchPeerData(ctx context.Context, hash, role string, values map[string]interface{}) error {
	url := fmt.Sprintf("%s/pairings/%s/%s.json", firebaseDB, hash, normalizeRole(role))
	body, err := json.Marshal(values)
	if err != nil {
		return fmt.Errorf("encode Firebase peer update: %w", err)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPatch, url, bytes.NewReader(body))
	if err != nil {
		return fmt.Errorf("create Firebase peer update: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := protectedHTTPClient(10 * time.Second).Do(req)
	if err != nil {
		return fmt.Errorf("send Firebase peer update: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode < http.StatusOK || resp.StatusCode >= http.StatusMultipleChoices {
		return fmt.Errorf("Firebase returned HTTP %s while updating peer status", resp.Status)
	}
	return nil
}

func listenPeerEndpoint(ctx context.Context, hash, peerRole string) {
	url := fmt.Sprintf("%s/pairings/%s/%s.json", firebaseDB, hash, normalizeRole(peerRole))
	lastFailureLog := time.Time{}
	reportFailure := func(err error) {
		message := safeErrorMessage(err, hash)
		updateStatus(map[string]interface{}{
			"peerFeedConnected": false,
			"lastError":         message,
			"lastErrorStage":    "peer_directory",
		})
		if time.Since(lastFailureLog) >= 15*time.Second {
			log.Printf("[vpnengine] Peer directory unavailable: %s", message)
			lastFailureLog = time.Now()
		}
	}

	for {
		select {
		case <-ctx.Done():
			return
		default:
		}

		req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
		if err != nil {
			reportFailure(err)
			time.Sleep(2 * time.Second)
			continue
		}
		req.Header.Set("Accept", "text/event-stream")
		client := protectedHTTPClient(0)
		resp, err := client.Do(req)
		if err != nil {
			reportFailure(err)
			time.Sleep(2 * time.Second)
			continue
		}
		if resp.StatusCode < http.StatusOK || resp.StatusCode >= http.StatusMultipleChoices {
			reportFailure(fmt.Errorf("Firebase returned HTTP %s", resp.Status))
			resp.Body.Close()
			time.Sleep(2 * time.Second)
			continue
		}
		lastFailureLog = time.Time{}
		updateStatus(map[string]interface{}{
			"peerFeedConnected": true,
			"stage":             "waiting_for_peer",
			"lastError":         "",
		})
		log.Printf("[vpnengine] Peer directory stream connected; waiting for %s endpoint", peerRole)

		reader := bufio.NewReader(resp.Body)
		for {
			line, err := reader.ReadString('\n')
			if err != nil {
				if ctx.Err() == nil {
					reportFailure(fmt.Errorf("peer directory stream ended: %v", err))
				}
				break
			}
			line = strings.TrimSpace(line)
			if strings.HasPrefix(line, "data: ") {
				data := strings.TrimPrefix(line, "data: ")
				if data == "null" || data == "{}" {
					continue
				}
				var event map[string]interface{}
				if err := json.Unmarshal([]byte(data), &event); err != nil {
					log.Printf("[vpnengine] Ignoring malformed peer directory event: %v", err)
					continue
				}

				target := event
				if d, ok := event["data"].(map[string]interface{}); ok {
					target = d
				}

				ip, _ := target["publicIp"].(string)
				port, _ := target["publicPort"].(float64)
				pubKey, _ := target["wireguardPublicKey"].(string)
				peerCanGateway, _ := target["internetGateway"].(bool)
				mu.Lock()
				oldGateway, _ := status["peerInternetGateway"].(bool)
				status["peerInternetGateway"] = peerCanGateway
				gatewayUnavailable := internetMode && !peerCanGateway
				status["gatewayUnavailable"] = gatewayUnavailable
				if gatewayUnavailable {
					status["state"] = "ERROR"
					status["stage"] = "gateway_unavailable"
					status["lastError"] = "The paired peer does not provide internet gateway forwarding"
				}
				mu.Unlock()
				peerCapabilityChanged := oldGateway != peerCanGateway
				if gatewayUnavailable {
					log.Printf("[vpnengine] Internet mode requested, but the paired peer is not an internet gateway")
					continue
				}

				if pubKey != "" && ip != "" && ip != "0.0.0.0" && port > 0 {
					mu.Lock()
					oldIP, _ := status["peerIp"].(string)
					oldPort, _ := status["peerPort"].(int)
					oldKey, _ := status["peerPublicKey"].(string)
					status["peerIp"] = ip
					status["peerPort"] = int(port)
					status["peerPublicKey"] = pubKey
					status["peerEndpointReady"] = true
					status["stage"] = "peer_endpoint_received"
					if peerCapabilityChanged {
						status["state"] = "CONNECTING"
					}
					status["lastError"] = ""
					mu.Unlock()
					if oldIP != ip || oldPort != int(port) || oldKey != pubKey || peerCapabilityChanged {
						log.Printf("[vpnengine] Peer endpoint changed: %s:%d", ip, int(port))
						select {
						case peerUpdateCh <- struct{}{}:
						default:
						}
					}
				}
			}
		}
		resp.Body.Close()
		time.Sleep(2 * time.Second)
	}
}

func heartbeatLoop(ctx context.Context, hash, role string) {
	ticker := time.NewTicker(15 * time.Second)
	defer ticker.Stop()
	for {
		requestStunBinding()
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		case <-forceStunCh:
		}
	}
}

func requestStunBinding() {
	mu.Lock()
	bind, addr := stunBind, stunAddr
	mu.Unlock()
	if bind == nil {
		return
	}
	if addr == nil {
		updateStatus(map[string]interface{}{"stunState": "server_unavailable"})
		return
	}
	req := make([]byte, 20)
	binary.BigEndian.PutUint16(req[0:2], 0x0001)
	binary.BigEndian.PutUint32(req[4:8], 0x2112A442)
	txid := make([]byte, 12)
	if _, err := rand.Read(txid); err != nil {
		recordError("stun_random", err, "")
		return
	}
	copy(req[8:20], txid)
	if err := bind.SendStunPacket(req, addr); err != nil {
		updateStatus(map[string]interface{}{"stunState": "send_failed"})
		recordError("stun_send", err, "")
		return
	}
	updateStatus(map[string]interface{}{"stunState": "request_sent"})
}

func parseStunResponse(resp []byte) (string, int, error) {
	n := len(resp)
	if n < 20 {
		return "", 0, fmt.Errorf("short STUN response")
	}
	pos := 20
	for pos+4 <= n {
		atype := binary.BigEndian.Uint16(resp[pos : pos+2])
		alen := int(binary.BigEndian.Uint16(resp[pos+2 : pos+4]))
		pos += 4
		if atype == 0x0020 && alen >= 8 {
			xport := binary.BigEndian.Uint16(resp[pos+2 : pos+4])
			port := int(xport ^ (0x2112))
			xaddr := binary.BigEndian.Uint32(resp[pos+4 : pos+8])
			ipInt := xaddr ^ 0x2112A442
			ip := net.IPv4(byte(ipInt>>24), byte(ipInt>>16), byte(ipInt>>8), byte(ipInt)).String()
			return ip, port, nil
		}
		pos += (alen + 3) &^ 3
	}
	return "", 0, fmt.Errorf("no XOR-MAPPED-ADDRESS")
}

func updateLocalEndpoint(ctx context.Context, hash, role, ip string, port int, peerPublicKey string) {
	mu.Lock()
	previousIP, _ := status["publicIp"].(string)
	previousPort, _ := status["publicPort"].(int)
	status["publicIp"], status["publicPort"] = ip, port
	status["stunState"] = "mapped"
	mu.Unlock()
	if previousIP != ip || previousPort != port {
		log.Printf("[vpnengine] STUN mapped public endpoint %s:%d", ip, port)
		updateStatus(map[string]interface{}{"localEndpointState": "publishing"})
		go func() {
			writeCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
			defer cancel()
			endpointPublishMu.Lock()
			defer endpointPublishMu.Unlock()
			mu.Lock()
			advertiseInternetGateway := internetGateway
			mu.Unlock()
			_ = writeEndpointToFirebase(writeCtx, hash, role, ip, port, peerPublicKey, advertiseInternetGateway)
		}()
	}
}

func deriveIdentity(pair, role, secret string) {
	seed := sha256.Sum256([]byte("orbitx/wireguard/private/" + pair + "/" + normalizeRole(role) + "/" + secret))
	copy(privateKey[:], seed[:])
	privateKey[0] &= 248
	privateKey[31] &= 127
	privateKey[31] |= 64
	curve25519.ScalarBaseMult(&publicKey, &privateKey)
	presharedKey = sha256.Sum256([]byte("orbitx/wireguard/psk/" + pair + "/" + secret))
}

func derivePresharedKey() []byte {
	return presharedKey[:]
}

func protectedHTTPClient(timeout time.Duration) *http.Client {
	dialer := &net.Dialer{
		Timeout: timeout,
		Control: func(network, address string, conn syscall.RawConn) error {
			return conn.Control(func(fd uintptr) { C.ProtectSocketFdC(C.int(fd)) })
		},
	}
	return &http.Client{
		Timeout:   timeout,
		Transport: &http.Transport{DialContext: dialer.DialContext},
	}
}

func normalizeRole(role string) string {
	r := strings.ToLower(role)
	if r == "host" || r == "master" {
		return "master"
	}
	return "slave"
}

func oppositeRole(role string) string {
	if normalizeRole(role) == "master" {
		return "slave"
	}
	return "master"
}

func updateStatus(m map[string]interface{}) {
	mu.Lock()
	defer mu.Unlock()
	for k, v := range m {
		status[k] = v
	}
}

func safeErrorMessage(err error, redactedValue string) string {
	message := err.Error()
	if redactedValue != "" {
		message = strings.ReplaceAll(message, redactedValue, "[redacted]")
	}
	return message
}

func recordError(stage string, err error, pairingHash string) {
	message := safeErrorMessage(err, pairingHash)
	updateStatus(map[string]interface{}{"lastError": message, "lastErrorStage": stage})
	log.Printf("[vpnengine] %s: %s", stage, message)
}

func statusJSON() string {
	mu.Lock()
	defer mu.Unlock()
	value, err := json.Marshal(status)
	if err != nil {
		return `{"state":"UNKNOWN"}`
	}
	return string(value)
}

//export GetStatusJSON
func GetStatusJSON() *C.char {
	return C.CString(statusJSON())
}

//export FreeCString
func FreeCString(value *C.char) {
	if value != nil {
		C.free(unsafe.Pointer(value))
	}
}

//export StopEngine
func StopEngine() C.int {
	engineMu.Lock()
	defer engineMu.Unlock()

	mu.Lock()
	cancel := cancelFn
	dev := wgDevice
	pair := enginePair
	role := engineRole
	mu.Unlock()
	if pair != "" && role != "" {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		if err := patchPeerData(ctx, pair, role, map[string]interface{}{
			"online":          false,
			"internetGateway": false,
		}); err != nil {
			log.Printf("[vpnengine] Failed to publish offline state: %v", err)
		}
		cancel()
	}

	mu.Lock()
	cancelFn = nil
	engineCtx = nil
	enginePair = ""
	engineRole = ""
	enginePublicKey = ""
	wgDevice = nil
	tunFd = 0
	stunBind = nil
	stunAddr = nil
	if cancel != nil {
		cancel()
	}
	mu.Unlock()

	if dev != nil {
		dev.Close()
	}

	mu.Lock()
	status = map[string]interface{}{"state": "DISCONNECTED", "stage": "stopped"}
	mu.Unlock()
	return 0
}

//export Java_com_shiva2232_orbitx_VpnBridge_notifyNetworkChanged
func Java_com_shiva2232_orbitx_VpnBridge_notifyNetworkChanged(env *C.JNIEnv, clazz C.jclass) C.jint {
	select {
	case forceStunCh <- struct{}{}:
	default:
	}
	return 0
}

func main() {}
