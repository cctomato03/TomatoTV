/** 全局氛围背景：暖白底 + 品牌色/紫色低饱和光晕 */
@Component
export struct AmbientBackground {
  build() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 140,
          colors: [[$r('app.color.ambient_start'), 0], [$r('app.color.ambient_mid'), 0.38], [$r('app.color.ambient_end'), 0.72], [$r('app.color.ambient_end'), 1]]
        })

      Column()
        .width(560)
        .height(560)
        .radialGradient({
          center: [280, 280],
          radius: 280,
          colors: [[$r('app.color.ambient_glow_brand'), 0], [$r('app.color.ambient_glow_brand'), 0.28],
            [Color.Transparent, 1]]
        })
        .position({ x: -160, y: -220 })

      Column()
        .width(520)
        .height(520)
        .radialGradient({
          center: [260, 260],
          radius: 260,
          colors: [[$r('app.color.ambient_glow_egg'), 0], [$r('app.color.ambient_glow_egg'), 0.3],
            [Color.Transparent, 1]]
        })
        .position({ x: '68%', y: '52%' })
    }
    .width('100%')
    .height('100%')
    .clip(true)
    .hitTestBehavior(HitTestMode.None)
  }
}
