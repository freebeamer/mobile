import 'package:flutter/material.dart';

import 'app.dart';
import 'core/di/service_locator.dart';
import 'core/logging/log_review_service.dart';

void main() {
  setupServiceLocator();
  // Publish any logs left over from sessions at the car (no internet
  // there) now that the app is open again.
  sl<LogReviewService>().start();
  runApp(const FreeBeamerMobileApp());
}
