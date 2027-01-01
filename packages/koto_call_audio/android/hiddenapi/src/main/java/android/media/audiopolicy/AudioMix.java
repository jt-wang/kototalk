package android.media.audiopolicy;
import android.media.AudioFormat;
/** Compile-only stub of the hidden AOSP class; not packaged. */
public class AudioMix {
    public static final int ROUTE_FLAG_LOOP_BACK = 0x2;
    public static final int ROUTE_FLAG_LOOP_BACK_RENDER = 0x3;
    public static class Builder {
        public Builder(AudioMixingRule rule) { throw new RuntimeException("stub"); }
        public Builder setFormat(AudioFormat f) { throw new RuntimeException("stub"); }
        public Builder setRouteFlags(int flags) { throw new RuntimeException("stub"); }
        public AudioMix build() { throw new RuntimeException("stub"); }
    }
    public AudioFormat getFormat() { throw new RuntimeException("stub"); }
    public String getRegistration() { throw new RuntimeException("stub"); }
}
