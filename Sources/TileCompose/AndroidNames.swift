#if os(Android) || os(Linux)
import MetalCompose

// Foundation and MetalCompose both have these on Android; here they mean MetalCompose's.
public typealias CGFloat = MetalCompose.CGFloat
public typealias CGSize = MetalCompose.CGSize
public typealias CGPoint = MetalCompose.CGPoint
public typealias CGRect = MetalCompose.CGRect
#endif
