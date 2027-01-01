package android.media.audiopolicy;
import android.media.AudioAttributes;
/** Compile-only stub of the hidden AOSP class; not packaged. Values from AOSP main AudioMixingRule.java. */
public class AudioMixingRule {
    public static final int RULE_MATCH_ATTRIBUTE_USAGE = 0x1;
    public static final int RULE_MATCH_ATTRIBUTE_CAPTURE_PRESET = 0x1 << 1;
    public static final int RULE_MATCH_UID = 0x1 << 2;
    /** MIX_ROLE_PLAYERS == AudioMix.MIX_TYPE_PLAYERS. */
    public static final int MIX_ROLE_PLAYERS = 0;
    /** MIX_ROLE_INJECTOR == AudioMix.MIX_TYPE_RECORDERS (AudioMixingRule.java:289, AudioMix.java:147). */
    public static final int MIX_ROLE_INJECTOR = 1;
    public static class Builder {
        public Builder() { throw new RuntimeException("stub"); }
        public Builder addRule(AudioAttributes a, int rule) { throw new RuntimeException("stub"); }
        public Builder addMixRule(int rule, Object property) { throw new RuntimeException("stub"); }
        public Builder excludeMixRule(int rule, Object property) { throw new RuntimeException("stub"); }
        public Builder allowPrivilegedPlaybackCapture(boolean allow) { throw new RuntimeException("stub"); }
        public Builder voiceCommunicationCaptureAllowed(boolean allowed) { throw new RuntimeException("stub"); }
        public Builder setTargetMixRole(int role) { throw new RuntimeException("stub"); }
        public AudioMixingRule build() { throw new RuntimeException("stub"); }
    }
}
