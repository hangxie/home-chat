package turn

import (
	"reflect"
	"testing"
)

func TestSpokenStripsMarkdownAndEmoji(t *testing.T) {
	in := "### **Hello** [world](https://example.com) 🚀 visit https://foo.bar/baz!"
	got := Spoken(in)
	want := "Hello world visit"
	if got != want {
		t.Fatalf("Spoken() = %q, want %q", got, want)
	}
}

func TestChunkerDecimalsAndPauses(t *testing.T) {
	c := NewChunker()
	var chunks []string
	chunks = append(chunks, c.Feed("Pi is about 3.14, and it goes on forever. ", false)...)
	chunks = append(chunks, c.Feed("你好世界！第二句。", true)...)

	want := []string{
		"Pi is about 3.14,",
		"and it goes on forever.",
		"你好世界！",
		"第二句。",
	}
	if !reflect.DeepEqual(chunks, want) {
		t.Fatalf("chunks = %#v, want %#v", chunks, want)
	}
}

func TestChunkBoundariesAcrossDeltas(t *testing.T) {
	for input, want := range map[string]string{
		"真的吗？！":               "真的吗？！",
		"The total is 1,000.": "The total is 1,000.",
		"Meet here at 10:30.": "Meet here at 10:30.",
		"Please visit https://example.org:8080/a,b today.": "Please visit today.",
	} {
		c := NewChunker()
		var got []string
		for _, r := range input {
			got = append(got, c.Feed(string(r), false)...)
		}
		got = append(got, c.Feed("", true)...)
		if !reflect.DeepEqual(got, []string{want}) {
			t.Errorf("%q: %q", input, got)
		}
	}
}
