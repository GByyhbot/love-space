package service

import (
	"bytes"
	"encoding/binary"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"math"
	"os"
	"strconv"
	"strings"
	"time"
)

const (
	tagExifIFDPointer    = 0x8769
	tagGPSIFDPointer     = 0x8825
	tagDateTimeOriginal  = 36867
	tagDateTimeDigitized = 36868
	tagOffsetTimeOrig    = 36881
	tagOffsetTime        = 36880

	tagGPSLatRef = 1
	tagGPSLat    = 2
	tagGPSLngRef = 3
	tagGPSLng    = 4
)

func verifyImageFile(path, mime string) bool {
	if mime == "image/heic" || mime == "image/heif" {
		return true
	}
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()

	if mime == "image/webp" {
		hdr := make([]byte, 16)
		n, err := io.ReadFull(f, hdr)
		if err != nil && n < 16 {
			return false
		}
		if string(hdr[0:4]) != "RIFF" || string(hdr[8:12]) != "WEBP" {
			return false
		}
		fourcc := string(hdr[12:16])
		return fourcc == "VP8 " || fourcc == "VP8L" || fourcc == "VP8X"
	}

	_, _, err = image.Decode(f)
	return err == nil
}

func sniffMediaFile(path, mime string) bool {
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	buf := make([]byte, 32)
	n, _ := io.ReadFull(f, buf)
	b := buf[:n]

	switch mime {
	case "video/mp4", "audio/mp4":
		return len(b) >= 8 && string(b[4:8]) == "ftyp"
	case "video/quicktime":
		return len(b) >= 8 && (string(b[4:8]) == "ftyp" || string(b[4:8]) == "moov" || string(b[4:8]) == "wide")
	case "video/webm", "audio/webm":
		return len(b) >= 4 && b[0] == 0x1a && b[1] == 0x45 && b[2] == 0xdf && b[3] == 0xa3
	case "audio/ogg":
		return len(b) >= 4 && string(b[0:4]) == "OggS"
	case "audio/wav", "audio/x-wav":
		return len(b) >= 12 && string(b[0:4]) == "RIFF" && string(b[8:12]) == "WAVE"
	case "audio/flac":
		return len(b) >= 4 && string(b[0:4]) == "fLaC"
	case "audio/mpeg":
		return (len(b) >= 3 && string(b[0:3]) == "ID3") || (len(b) > 1 && b[0] == 0xff && (b[1]&0xe0) == 0xe0)
	case "audio/aac":
		return len(b) > 1 && b[0] == 0xff && (b[1]&0xf0) == 0xf0
	default:
		return true
	}
}

func validateWGS84(lat, lng float64) (*float64, *float64) {
	if math.IsNaN(lat) || math.IsInf(lat, 0) || math.IsNaN(lng) || math.IsInf(lng, 0) {
		return nil, nil
	}
	if lat < -90.0 || lat > 90.0 || lng < -180.0 || lng > 180.0 {
		return nil, nil
	}
	if math.Abs(lat) < 1e-6 && math.Abs(lng) < 1e-6 {
		return nil, nil
	}
	la, ln := lat, lng
	return &la, &ln
}

func parseClientGPS(rawLat, rawLng *string) (*float64, *float64) {
	if rawLat == nil || rawLng == nil {
		return nil, nil
	}
	ls := strings.TrimSpace(*rawLat)
	ns := strings.TrimSpace(*rawLng)
	if ls == "" || ns == "" {
		return nil, nil
	}
	lat, err1 := strconv.ParseFloat(ls, 64)
	lng, err2 := strconv.ParseFloat(ns, 64)
	if err1 != nil || err2 != nil {
		return nil, nil
	}
	return validateWGS84(lat, lng)
}

func parseExifOffset(raw string) *time.Location {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil
	}
	sign := 1
	if s[0] == '-' {
		sign = -1
		s = s[1:]
	} else if s[0] == '+' {
		s = s[1:]
	}
	s = strings.ReplaceAll(s, ":", "")
	if len(s) < 2 {
		return nil
	}
	h, err := strconv.Atoi(s[:2])
	if err != nil || h > 23 {
		return nil
	}
	m := 0
	if len(s) >= 4 {
		m, err = strconv.Atoi(s[2:4])
		if err != nil || m > 59 {
			return nil
		}
	}
	return time.FixedZone("", sign*(h*3600+m*60))
}

func parseExifDateTime(raw, offsetRaw, defaultTZ string) *float64 {
	s := strings.TrimSpace(strings.TrimRight(raw, "\x00"))
	if s == "" || strings.HasPrefix(s, "0000") {
		return nil
	}
	loc := parseExifOffset(strings.TrimRight(offsetRaw, "\x00"))
	if loc == nil {
		loc = resolveSpaceLocation(map[string]any{"timezone": defaultTZ})
	}
	t, err := time.ParseInLocation("2006:01:02 15:04:05", s, loc)
	if err != nil {
		return nil
	}
	sec := float64(t.UnixNano()) / 1e9
	return &sec
}

type tiffEntry struct {
	tag   uint16
	typ   uint16
	count uint32
	val   []byte // raw 4-byte value/offset field
}

func readTIFFIFD(data []byte, bo binary.ByteOrder, offset uint32) map[uint16]tiffEntry {
	out := make(map[uint16]tiffEntry)
	if int(offset)+2 > len(data) {
		return out
	}
	n := int(bo.Uint16(data[offset : offset+2]))
	pos := int(offset) + 2
	for i := 0; i < n; i++ {
		if pos+12 > len(data) {
			break
		}
		tag := bo.Uint16(data[pos : pos+2])
		typ := bo.Uint16(data[pos+2 : pos+4])
		count := bo.Uint32(data[pos+4 : pos+8])
		out[tag] = tiffEntry{tag: tag, typ: typ, count: count, val: data[pos+8 : pos+12]}
		pos += 12
	}
	return out
}

func tiffASCII(data []byte, bo binary.ByteOrder, e tiffEntry) string {
	if e.typ != 2 || e.count == 0 {
		return ""
	}
	if e.count <= 4 {
		return strings.TrimRight(string(e.val[:e.count]), "\x00")
	}
	off := int(bo.Uint32(e.val))
	if off < 0 || off+int(e.count) > len(data) {
		return ""
	}
	return strings.TrimRight(string(data[off:off+int(e.count)]), "\x00")
}

func tiffUint32(bo binary.ByteOrder, e tiffEntry) (uint32, bool) {
	if e.typ == 4 && e.count == 1 {
		return bo.Uint32(e.val), true
	}
	if e.typ == 3 && e.count == 1 {
		return uint32(bo.Uint16(e.val[:2])), true
	}
	return 0, false
}

func tiffDMS(data []byte, bo binary.ByteOrder, e tiffEntry) (float64, bool) {
	if (e.typ != 5 && e.typ != 10) || e.count < 3 {
		return 0, false
	}
	off := int(bo.Uint32(e.val))
	if off < 0 || off+24 > len(data) {
		return 0, false
	}
	parts := [3]float64{}
	for i := 0; i < 3; i++ {
		if e.typ == 5 {
			num := bo.Uint32(data[off+i*8 : off+i*8+4])
			den := bo.Uint32(data[off+i*8+4 : off+i*8+8])
			if den == 0 {
				return 0, false
			}
			parts[i] = float64(num) / float64(den)
		} else {
			num := int32(bo.Uint32(data[off+i*8 : off+i*8+4]))
			den := int32(bo.Uint32(data[off+i*8+4 : off+i*8+8]))
			if den == 0 {
				return 0, false
			}
			parts[i] = float64(num) / float64(den)
		}
	}
	deg := parts[0] + parts[1]/60.0 + parts[2]/3600.0
	if math.IsNaN(deg) || math.IsInf(deg, 0) {
		return 0, false
	}
	return deg, true
}

func findEXIFTIFF(path string) []byte {
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	// Read up to 16 MiB header area (EXIF is almost always in the first 64 KiB).
	buf, err := io.ReadAll(io.LimitReader(f, 2<<20))
	if err != nil || len(buf) < 12 {
		return nil
	}

	// JPEG: FF D8 ... APP1 (FF E1) containing "Exif\0\0"
	if buf[0] == 0xff && buf[1] == 0xd8 {
		pos := 2
		for pos+4 <= len(buf) {
			if buf[pos] != 0xff {
				break
			}
			marker := buf[pos+1]
			if marker == 0xda || marker == 0xd9 { // SOS / EOI
				break
			}
			segLen := int(binary.BigEndian.Uint16(buf[pos+2 : pos+4]))
			if segLen < 2 || pos+2+segLen > len(buf) {
				break
			}
			payload := buf[pos+4 : pos+2+segLen]
			if marker == 0xe1 && len(payload) > 6 && bytes.HasPrefix(payload, []byte("Exif\x00\x00")) {
				return payload[6:]
			}
			pos += 2 + segLen
		}
		return nil
	}

	// PNG: 8-byte signature + eXIf chunk
	if bytes.HasPrefix(buf, []byte("\x89PNG\r\n\x1a\n")) {
		pos := 8
		for pos+12 <= len(buf) {
			cLen := int(binary.BigEndian.Uint32(buf[pos : pos+4]))
			cType := string(buf[pos+4 : pos+8])
			if cLen < 0 || pos+12+cLen > len(buf) {
				break
			}
			if cType == "eXIf" {
				return buf[pos+8 : pos+8+cLen]
			}
			if cType == "IEND" {
				break
			}
			pos += 12 + cLen
		}
		return nil
	}

	// WebP: RIFF....WEBP + EXIF chunk
	if string(buf[0:4]) == "RIFF" && string(buf[8:12]) == "WEBP" {
		pos := 12
		for pos+8 <= len(buf) {
			cType := string(buf[pos : pos+4])
			cLen := int(binary.LittleEndian.Uint32(buf[pos+4 : pos+8]))
			if cLen < 0 || pos+8+cLen > len(buf) {
				break
			}
			if cType == "EXIF" {
				payload := buf[pos+8 : pos+8+cLen]
				if bytes.HasPrefix(payload, []byte("Exif\x00\x00")) {
					return payload[6:]
				}
				return payload
			}
			pos += 8 + cLen + (cLen & 1)
		}
		return nil
	}
	return nil
}

func extractImageEXIF(path string, defaultTZ string) (takenAt *float64, gpsLat *float64, gpsLng *float64) {
	defer func() {
		if recover() != nil {
			takenAt, gpsLat, gpsLng = nil, nil, nil
		}
	}()
	tiff := findEXIFTIFF(path)
	if len(tiff) < 8 {
		return nil, nil, nil
	}
	var bo binary.ByteOrder
	switch string(tiff[0:2]) {
	case "II":
		bo = binary.LittleEndian
	case "MM":
		bo = binary.BigEndian
	default:
		return nil, nil, nil
	}
	if bo.Uint16(tiff[2:4]) != 0x002a {
		return nil, nil, nil
	}
	ifd0Off := bo.Uint32(tiff[4:8])
	ifd0 := readTIFFIFD(tiff, bo, ifd0Off)

	// DateTimeOriginal / DateTimeDigitized (never DateTime 306!)
	var exifIFD map[uint16]tiffEntry
	if ptr, ok := ifd0[tagExifIFDPointer]; ok {
		if off, ok2 := tiffUint32(bo, ptr); ok2 {
			exifIFD = readTIFFIFD(tiff, bo, off)
		}
	}
	findTag := func(tag uint16) (tiffEntry, bool) {
		if exifIFD != nil {
			if e, ok := exifIFD[tag]; ok {
				return e, true
			}
		}
		e, ok := ifd0[tag]
		return e, ok
	}
	dtRaw := ""
	if e, ok := findTag(tagDateTimeOriginal); ok {
		dtRaw = tiffASCII(tiff, bo, e)
	}
	if dtRaw == "" {
		if e, ok := findTag(tagDateTimeDigitized); ok {
			dtRaw = tiffASCII(tiff, bo, e)
		}
	}
	if dtRaw != "" {
		offRaw := ""
		if e, ok := findTag(tagOffsetTimeOrig); ok {
			offRaw = tiffASCII(tiff, bo, e)
		}
		if offRaw == "" {
			if e, ok := findTag(tagOffsetTime); ok {
				offRaw = tiffASCII(tiff, bo, e)
			}
		}
		takenAt = parseExifDateTime(dtRaw, offRaw, defaultTZ)
	}

	// GPS IFD
	if ptr, ok := ifd0[tagGPSIFDPointer]; ok {
		if off, ok2 := tiffUint32(bo, ptr); ok2 {
			gpsIFD := readTIFFIFD(tiff, bo, off)
			latE, ok1 := gpsIFD[tagGPSLat]
			lngE, ok2 := gpsIFD[tagGPSLng]
			if ok1 && ok2 {
				lat, lOk := tiffDMS(tiff, bo, latE)
				lng, nOk := tiffDMS(tiff, bo, lngE)
				if lOk && nOk {
					if refE, has := gpsIFD[tagGPSLatRef]; has && strings.EqualFold(strings.TrimSpace(tiffASCII(tiff, bo, refE)), "S") {
						lat = -lat
					}
					if refE, has := gpsIFD[tagGPSLngRef]; has && strings.EqualFold(strings.TrimSpace(tiffASCII(tiff, bo, refE)), "W") {
						lng = -lng
					}
					gpsLat, gpsLng = validateWGS84(lat, lng)
				}
			}
		}
	}
	return takenAt, gpsLat, gpsLng
}
