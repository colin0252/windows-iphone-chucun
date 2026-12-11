import SwiftUI

/// 液态玻璃背景：缓慢流动的多彩光斑。配合 .ultraThinMaterial 产生玻璃折射/透光感。
/// 说明：这是 iOS 16+ 可用的「材质 + 渐变」近似实现；若用 Xcode 26 / iOS 26 SDK 构建，
/// 可改用系统原生 .glassEffect / GlassEffectContainer 获得真正的 Liquid Glass。
struct LiquidGlassBackground: View {
    @State private var animate = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.06, green: 0.09, blue: 0.18),
                        Color(red: 0.10, green: 0.06, blue: 0.22)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Circle()
                    .fill(Color(red: 0.31, green: 0.60, blue: 1.0).opacity(0.55))
                    .frame(width: w * 0.95)
                    .blur(radius: 85)
                    .offset(x: animate ? w * 0.28 : -w * 0.28,
                            y: animate ? -h * 0.18 : h * 0.16)
                Circle()
                    .fill(Color(red: 0.80, green: 0.35, blue: 0.96).opacity(0.45))
                    .frame(width: w * 0.85)
                    .blur(radius: 95)
                    .offset(x: animate ? -w * 0.22 : w * 0.30,
                            y: animate ? h * 0.26 : -h * 0.10)
                Circle()
                    .fill(Color(red: 0.20, green: 0.92, blue: 0.82).opacity(0.35))
                    .frame(width: w * 0.62)
                    .blur(radius: 85)
                    .offset(x: animate ? w * 0.12 : -w * 0.12,
                            y: animate ? h * 0.30 : h * 0.04)
            }
            .frame(width: w, height: h)
            .onAppear {
                withAnimation(.easeInOut(duration: 9).repeatForever(autoreverses: true)) {
                    animate = true
                }
            }
        }
        .ignoresSafeArea()
    }
}

/// 液态玻璃面板：半透明材质 + 高光描边 + 柔和阴影。
struct GlassPanel: ViewModifier {
    var cornerRadius: CGFloat = 20

    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.55), Color.white.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(color: Color.black.opacity(0.28), radius: 18, x: 0, y: 10)
    }
}

extension View {
    /// 套一层液态玻璃面板。
    func glassPanel(cornerRadius: CGFloat = 20) -> some View {
        modifier(GlassPanel(cornerRadius: cornerRadius))
    }

    /// 让 List / Form 的默认背景透明，露出底层玻璃背景。
    func glassScrollBackground() -> some View {
        self.scrollContentBackground(.hidden)
    }
}
