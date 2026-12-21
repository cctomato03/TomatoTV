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

      Circle({ width: 320, height: 320 })
        .fill($r('app.color.ambient_glow_brand'))
        .blur(90)
        .position({ x: -100, y: -120 })

      Circle({ width: 280, height: 280 })
        .fill($r('app.color.ambient_glow_egg'))
        .blur(100)
        .position({ x: '72%', y: '58%' })
    }
    .width('100%')
    .height('100%')
    .clip(true)
    .hitTestBehavior(HitTestMode.None)
  }
}
