#if os(Android) || os(Linux)
import SwiftMultiplatform

// Foundation and SwiftMultiplatform both have these on Android; here they mean SwiftMultiplatform's.
public typealias CGFloat = SwiftMultiplatform.CGFloat
public typealias CGSize = SwiftMultiplatform.CGSize
public typealias CGPoint = SwiftMultiplatform.CGPoint
public typealias CGRect = SwiftMultiplatform.CGRect
#endif
