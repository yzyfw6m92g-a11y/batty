package main

import (
	"bytes"
	"encoding/binary"
	"image"
	"image/color"
	"image/png"
	"math"
)

var (
	colorLight    = color.NRGBA{0xF4, 0xF4, 0xF0, 0xFF}
	colorDark     = color.NRGBA{0x1C, 0x1C, 0x1E, 0xFF}
	colorLow      = color.NRGBA{0xFF, 0x45, 0x3A, 0xFF}
	colorCharging = color.NRGBA{0x32, 0xD7, 0x4B, 0xFF}
)

// trayIcon draws the tray icon as a .ico: a battery filled to the level, green while charging,
// red when low. Windows loads the large icon size and halves it for the tray at every display
// scale, so each size is drawn with lines that halve cleanly.
func trayIcon(percent int, charging, known, darkGlyph bool) []byte {
	sizes := []int{16, 20, 24, 32, 40, 48, 64, 96}
	images := make([][]byte, len(sizes))
	for i, s := range sizes {
		var buf bytes.Buffer
		_ = png.Encode(&buf, drawBattery(s, percent, charging, known, darkGlyph))
		images[i] = buf.Bytes()
	}
	return encodeICO(sizes, images)
}

func drawBattery(size, percent int, charging, known, darkGlyph bool) *image.NRGBA {
	img := image.NewNRGBA(image.Rect(0, 0, size, size))
	glyph := colorLight
	if darkGlyph {
		glyph = colorDark
	}
	unit := float64(size) / 32 // everything is designed on a 32 px grid
	px := func(v float64) int { return int(math.Round(v * unit)) }
	stroke := max(1, px(2))

	x0, x1 := px(2), px(27)
	y0, y1 := px(9), px(23)
	rect(img, x0, y0, x1, y0+stroke, glyph)
	rect(img, x0, y1-stroke, x1, y1, glyph)
	rect(img, x0, y0, x0+stroke, y1, glyph)
	rect(img, x1-stroke, y0, x1, y1, glyph)
	// The nub.
	rect(img, x1, px(13), x1+max(1, px(3)), px(19), glyph)

	if !known {
		return img
	}
	fill := glyph
	switch {
	case charging:
		fill = colorCharging
	case percent <= 20:
		fill = colorLow
	}
	gap := stroke
	ix0, iy0, ix1, iy1 := x0+stroke+gap, y0+stroke+gap, x1-stroke-gap, y1-stroke-gap
	width := int(math.Round(float64(ix1-ix0) * float64(min(max(percent, 0), 100)) / 100))
	if percent > 0 && width < 1 {
		width = 1
	}
	rect(img, ix0, iy0, ix0+width, iy1, fill)
	return img
}

func rect(img *image.NRGBA, x0, y0, x1, y1 int, c color.NRGBA) {
	for y := y0; y < y1; y++ {
		for x := x0; x < x1; x++ {
			img.SetNRGBA(x, y, c)
		}
	}
}

// encodeICO packs PNG images into an .ico file (PNG entries work from Windows Vista on).
func encodeICO(sizes []int, images [][]byte) []byte {
	var buf bytes.Buffer
	_ = binary.Write(&buf, binary.LittleEndian, [3]uint16{0, 1, uint16(len(images))})
	offset := 6 + 16*len(images)
	for i, data := range images {
		dim := byte(sizes[i])
		if sizes[i] >= 256 {
			dim = 0
		}
		entry := struct {
			W, H, Colors, Reserved byte
			Planes, BitCount       uint16
			Size, Offset           uint32
		}{dim, dim, 0, 0, 1, 32, uint32(len(data)), uint32(offset)}
		_ = binary.Write(&buf, binary.LittleEndian, entry)
		offset += len(data)
	}
	for _, data := range images {
		buf.Write(data)
	}
	return buf.Bytes()
}
