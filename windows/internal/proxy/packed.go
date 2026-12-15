package proxy

import (
	"bytes"
	"encoding/binary"
	"image"
	"image/png"
)

const maxPackedPixels = 4 * 1024 * 1024

var (
	pngSignature = []byte("\x89PNG\r\n\x1a\n")
	kwpMarker    = []byte("KWP1")
)

// PackedReferers are embed origins whose .ts segments may be PNG images carrying a transport stream.
var PackedReferers = map[string]bool{
	"https://frame.embedme.cfd/": true,
	"https://kingdome.cx/":       true,
}

func isTransportStream(data []byte) bool {
	return len(data) > 188 && data[0] == 0x47 && data[188] == 0x47
}

// UnpackSegment returns the MPEG transport stream hidden in a PNG segment: the RGB pixels start with
// "KWP1", a big-endian length, then the stream. Anything else is returned unchanged.
func UnpackSegment(data []byte) []byte {
	if !bytes.HasPrefix(data, pngSignature) {
		return data
	}
	config, err := png.DecodeConfig(bytes.NewReader(data))
	if err != nil || config.Width <= 0 || config.Height <= 0 || config.Width > maxPackedPixels/config.Height {
		return data
	}
	img, err := png.Decode(bytes.NewReader(data))
	if err != nil {
		return data
	}
	bounds := img.Bounds()
	width, height := bounds.Dx(), bounds.Dy()
	rgb := make([]byte, 0, width*height*3)
	switch src := img.(type) {
	case *image.RGBA:
		for y := 0; y < height; y++ {
			row := src.Pix[y*src.Stride : y*src.Stride+width*4]
			for x := 0; x < width; x++ {
				rgb = append(rgb, row[x*4], row[x*4+1], row[x*4+2])
			}
		}
	case *image.NRGBA:
		for y := 0; y < height; y++ {
			row := src.Pix[y*src.Stride : y*src.Stride+width*4]
			for x := 0; x < width; x++ {
				rgb = append(rgb, row[x*4], row[x*4+1], row[x*4+2])
			}
		}
	default:
		return data
	}
	if len(rgb) < 8 || !bytes.Equal(rgb[:4], kwpMarker) {
		return data
	}
	length := int(binary.BigEndian.Uint32(rgb[4:8]))
	if length <= 188 || length > len(rgb)-8 {
		return data
	}
	stream := rgb[8 : 8+length]
	if !isTransportStream(stream) {
		return data
	}
	return stream
}
