import 'package:flutter_test/flutter_test.dart';
import 'package:im_flutter/core/utils/rtc_call_util.dart';
import 'package:im_flutter/stores/config_store.dart';

void main() {
  test('enableRtcCallFromConfig always false on iOS build', () {
    expect(
      enableRtcCallFromConfig({
        'webrtc': {'enable': true},
      }),
      isFalse,
    );
    expect(
      enableRtcCallFromConfig({
        'enableRtcCall': true,
      }),
      isFalse,
    );
    expect(enableRtcCallFromConfig(null), isFalse);
  });

  test('RtcCallUtil.webrtcMaxChannel 对齐 maxChannel', () {
    expect(
      RtcCallUtil.webrtcMaxChannel({
        'webrtc': {'maxChannel': 6},
      }),
      6,
    );
    expect(RtcCallUtil.webrtcMaxChannel(null), 9);
  });
}
