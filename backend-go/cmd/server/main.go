package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/GByyhbot/love-space/backend-go/internal/config"
	"github.com/GByyhbot/love-space/backend-go/internal/crypto"
	"github.com/GByyhbot/love-space/backend-go/internal/httpapi"
	"github.com/GByyhbot/love-space/backend-go/internal/service"
	"github.com/GByyhbot/love-space/backend-go/internal/store"
)

func main() {
	cfg, err := config.Load()
	if err != nil {
		log.Fatalf("配置加载失败: %v", err)
	}
	initCtx, initCancel := context.WithTimeout(context.Background(), 5*time.Second)
	st, err := store.Open(initCtx, cfg.DataDir)
	initCancel()
	if err != nil {
		log.Fatalf("数据库打开失败（不会自动建库）: %v", err)
	}
	defer func() {
		if cerr := st.Close(); cerr != nil {
			log.Printf("关闭数据库出错: %v", cerr)
		}
	}()

	keys := crypto.NewKeyStore(cfg.DataDir)
	svc := service.New(cfg, st, keys)
	handler := httpapi.NewRouter(cfg, st, svc)

	ln, err := net.Listen("tcp", cfg.ListenAddr)
	if err != nil {
		log.Fatalf("监听 %s 失败: %v", cfg.ListenAddr, err)
	}

	workerCtx, cancelWorker := context.WithCancel(context.Background())
	defer cancelWorker()
	stopWorker, err := svc.StartWorker(workerCtx)
	if err != nil {
		log.Fatalf("worker: %v", err)
	}
	defer stopWorker()
	srv := &http.Server{
		Handler:           handler,
		ReadHeaderTimeout: cfg.ReadHeaderTimeout,
		ReadTimeout:       cfg.ReadTimeout,
		WriteTimeout:      cfg.WriteTimeout,
		IdleTimeout:       cfg.IdleTimeout,
	}

	errCh := make(chan error, 1)
	go func() {
		fmt.Printf("listen=%s\n", ln.Addr())
		log.Printf("love-go-core 已就绪: http://%s data_dir=%s", ln.Addr().String(), cfg.DataDir)
		errCh <- srv.Serve(ln)
	}()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	select {
	case sig := <-sigCh:
		cancelWorker()
		log.Printf("收到信号 %s，开始优雅退出...", sig)
		shutCtx, shutCancel := context.WithTimeout(context.Background(), cfg.ShutdownTimeout)
		defer shutCancel()
		if serr := srv.Shutdown(shutCtx); serr != nil {
			log.Printf("优雅退出超时或失败: %v", serr)
		}
	case serr := <-errCh:
		if !errors.Is(serr, http.ErrServerClosed) {
			log.Fatalf("HTTP 服务异常退出: %v", serr)
		}
	}
}
