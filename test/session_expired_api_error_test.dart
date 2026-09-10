import 'package:flutter_test/flutter_test.dart';
import 'package:vortek/core/http/api_result.dart';

void main() {
  test('business 400 must not be treated as session dead', () {
    expect(isSessionExpiredApiError(ApiException(400, '参数错误')), isFalse);
    expect(isSessionExpiredApiError(ApiException(400, '操作失败')), isFalse);
    expect(isSessionExpiredApiError(ApiException(429, '请求过于频繁')), isFalse);
  });

  test('401 and expired messages are session dead', () {
    expect(isSessionExpiredApiError(ApiException(401, '登录信息已过期')), isTrue);
    expect(isSessionExpiredApiError(ApiException(400, '登录信息已过期')), isTrue);
    expect(isSessionExpiredApiError(ApiException(400, '未登录')), isTrue);
    expect(isSessionExpiredApiError(ApiException(-1, 'token无效')), isTrue);
  });

  test('refresh classify: only real expiry logs out', () {
    expect(
      classifyRefreshApiResponse(code: 401, message: 'x'),
      RefreshSessionResult.authInvalid,
    );
    expect(
      classifyRefreshApiResponse(
        code: 10002,
        message: '您的登录信息已过期，请重新登录',
      ),
      RefreshSessionResult.authInvalid,
    );
    expect(
      classifyRefreshApiResponse(code: 10002, message: '网络繁忙'),
      RefreshSessionResult.transientFail,
    );
    expect(
      classifyRefreshApiResponse(code: 400, message: '参数错误'),
      RefreshSessionResult.transientFail,
    );
  });
}