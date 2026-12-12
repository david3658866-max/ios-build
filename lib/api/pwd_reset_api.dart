import '../core/http/dio_client.dart';

/// Ops password reset confirm APIs (APP).
class PwdResetApi {
  PwdResetApi(this._c);

  final DioClient _c;

  Future<Map<String, dynamic>?> pending() async {
    final data = await _c.get<dynamic>('/pwd-reset/pending');
    if (data == null) return null;
    if (data is Map<String, dynamic>) return data;
    if (data is Map) return Map<String, dynamic>.from(data);
    return null;
  }

  Future<Map<String, dynamic>?> confirm(String taskId) async {
    final data = await _c.post<dynamic>(
      '/pwd-reset/confirm',
      data: {'taskId': taskId},
    );
    if (data is Map<String, dynamic>) return data;
    if (data is Map) return Map<String, dynamic>.from(data);
    return null;
  }

  Future<Map<String, dynamic>?> reject(String taskId) async {
    final data = await _c.post<dynamic>(
      '/pwd-reset/reject',
      data: {'taskId': taskId},
    );
    if (data is Map<String, dynamic>) return data;
    if (data is Map) return Map<String, dynamic>.from(data);
    return null;
  }
}
