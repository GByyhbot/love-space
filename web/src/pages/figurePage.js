import { h } from 'vue'
import { markup } from './ui'
export default function figurePage(props) {
  const { icon } = props.models.figurePage()

  return [
    h('div', { class: 'figure-page' }, [
      h('div', { class: 'page-heading' }, [
        h('div', {}, [
          h('h1', {}, ['情侣摆拍参考']),
          h('p', {}, ['照着下面的姿势参考，拍一张属于你们的照片。']),
        ]),
        h(
          'a',
          { class: 'link-btn figure-open', href: '/pose-gallery/poses', target: '_blank', rel: 'noopener' },
          ['新标签打开 ', markup(icon('arrow'))],
        ),
      ]),
      h('div', { class: 'figure-frame' }, [
        h('iframe', {
          class: 'figure-iframe',
          src: '/pose-gallery/poses',
          title: '情侣姿势参考',
          loading: 'lazy',
          referrerpolicy: 'no-referrer',
        }),
      ]),
    ]),
  ]
}
