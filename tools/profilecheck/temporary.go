package main

import (
	"archive/zip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"time"
)

const xrayRelease = "v26.11.9"
const maxXrayArchive = 64 << 20
const maxXrayBinary = 96 << 20

type xrayAsset struct{ name, sha string }

var xrayAssets = map[string]xrayAsset{
	"darwin/amd64":  {"Xray-macos-64.zip", "488963e676e06f5e48547f9dd38116aaca8de4234959b4272ae8f284e658dfd0"},
	"darwin/arm64":  {"Xray-macos-arm64-v8a.zip", "233f0c66681cd0726f81a6b2b6ed6a5710869e312047b522e46ed53035bebd26"},
	"windows/amd64": {"Xray-windows-64.zip", "1262522266337b824f07beb8e1375786b437683b3890105469088f8e17e0a69d"},
	"windows/arm64": {"Xray-windows-arm64-v8a.zip", "9fdd48ff890e54ffdc37f92df9037c940fe4d4f914755b70cc644b97e9678a83"},
}

func temporaryXray(ctx context.Context, output io.Writer) (path string, cleanup func() error, failure error) {
	asset, ok := xrayAssets[runtime.GOOS+"/"+runtime.GOARCH]
	if !ok {
		return "", nil, errors.New("для этой системы нет временной сборки Xray")
	}
	dir, err := os.MkdirTemp("", "keenusb-xray-")
	if err != nil {
		return "", nil, errors.New("не удалось создать временный каталог Xray")
	}
	remove := func() error { return os.RemoveAll(dir) }
	defer func() {
		if failure != nil {
			_ = remove()
		}
	}()
	archive := filepath.Join(dir, "xray.zip")
	if err := downloadXray(ctx, asset, archive, output); err != nil {
		return "", nil, err
	}
	fmt.Fprintln(output, "Архив скачан, SHA-256 совпала. Распаковываю Xray для проверки.")
	name := "xray"
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	path = filepath.Join(dir, name)
	if err := extractXray(archive, path, name); err != nil {
		return "", nil, err
	}
	return path, remove, nil
}

func downloadXray(ctx context.Context, asset xrayAsset, path string, output io.Writer) error {
	client := &http.Client{Timeout: 90 * time.Second, CheckRedirect: func(req *http.Request, previous []*http.Request) error {
		if req.URL.Scheme != "https" || len(previous) > 5 {
			return errors.New("небезопасное перенаправление")
		}
		switch req.URL.Hostname() {
		case "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com":
			return nil
		default:
			return errors.New("перенаправление за пределы GitHub")
		}
	}}
	url := "https://github.com/XTLS/Xray-core/releases/download/" + xrayRelease + "/" + asset.name
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return errors.New("не удалось подготовить загрузку Xray")
	}
	response, err := client.Do(request)
	if err != nil {
		return errors.New("не удалось скачать Xray с GitHub, проверьте доступ к GitHub")
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK || response.ContentLength > maxXrayArchive {
		return errors.New("GitHub не отдал ожидаемый архив Xray")
	}
	fmt.Fprintln(output, "GitHub ответил. Загружаю архив Xray…")
	file, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return errors.New("не удалось сохранить временный архив Xray")
	}
	digest := sha256.New()
	const reportEvery = 8 << 20
	progress := &archiveProgress{Reader: io.LimitReader(response.Body, maxXrayArchive+1), output: output, next: reportEvery, step: reportEvery}
	n, copyErr := io.Copy(io.MultiWriter(file, digest), progress)
	closeErr := file.Close()
	if copyErr != nil || closeErr != nil || n <= 0 || n > maxXrayArchive {
		return errors.New("временный архив Xray не удалось загрузить целиком")
	}
	if hex.EncodeToString(digest.Sum(nil)) != asset.sha {
		return errors.New("SHA-256 архива Xray не совпал, запуск отменён")
	}
	return nil
}

type archiveProgress struct {
	io.Reader
	output            io.Writer
	total, next, step int64
}

func (progress *archiveProgress) Read(data []byte) (int, error) {
	n, err := progress.Reader.Read(data)
	progress.total += int64(n)
	if progress.total >= progress.next {
		fmt.Fprintf(progress.output, "Загружено %d МиБ.\n", progress.total>>20)
		progress.next += progress.step
	}
	return n, err
}

func extractXray(archive, path, name string) error {
	z, err := zip.OpenReader(archive)
	if err != nil {
		return errors.New("архив Xray не читается")
	}
	defer z.Close()
	for _, entry := range z.File {
		if entry.Name != name {
			continue
		}
		if !entry.Mode().IsRegular() || entry.UncompressedSize64 > maxXrayBinary || entry.UncompressedSize64 == 0 {
			break
		}
		source, err := entry.Open()
		if err != nil {
			break
		}
		defer source.Close()
		target, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0700)
		if err != nil {
			break
		}
		n, copyErr := io.Copy(target, io.LimitReader(source, maxXrayBinary+1))
		closeErr := target.Close()
		if copyErr == nil && closeErr == nil && n == int64(entry.UncompressedSize64) {
			return nil
		}
		break
	}
	return errors.New("из проверенного архива не удалось извлечь Xray")
}
