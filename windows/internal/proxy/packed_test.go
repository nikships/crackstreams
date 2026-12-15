package proxy

import (
	"bytes"
	"encoding/base64"
	"testing"
)

func TestUnpackSegmentExtractsKWP1TransportStream(t *testing.T) {
	packed, err := base64.StdEncoding.DecodeString("iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAOElEQVR42mP0Dg94tnLDhQr3/527mYkAjOoamsykABYDAwM6aOj38ztErAZGI2OTQeYHhlEwKAAA7/8Q+qDU5foAAAAASUVORK5CYII=")
	if err != nil {
		t.Fatal(err)
	}
	var want []byte
	for packet := 0; packet < 2; packet++ {
		want = append(want, 0x47)
		for k := 0; k < 187; k++ {
			want = append(want, byte((packet*7+k)%251))
		}
	}
	if got := UnpackSegment(packed); !bytes.Equal(got, want) {
		t.Fatalf("unexpected stream: %d bytes", len(got))
	}
	if got := UnpackSegment(want); !bytes.Equal(got, want) {
		t.Fatal("ordinary transport stream must pass through")
	}
	truncated := packed[:38]
	if got := UnpackSegment(truncated); !bytes.Equal(got, truncated) {
		t.Fatal("truncated PNG must pass through")
	}
}
