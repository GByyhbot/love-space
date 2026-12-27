import { h } from 'vue'
import { markup, title } from './ui'
export default function personalWishPage(props) {
  const { recordsOf, personalWishCard, empty } = props.models.personalWishPage()
  const wishes = recordsOf('personal_wish')
  return [
    title(
      '个人心愿',
      '写下的人可以直接回看，对方输入一次密码后就能一直看到。',
      'new-personal-wish',
      '许下心愿',
      'heart',
    ),
    h('p', { class: 'hint' }, [
      '心愿名称彼此可见。密码至少 6 位（建议纯数字），每条心愿都要不同；告诉对方后，对方解锁一次即可永久查看。',
    ]),
    markup(
      wishes.length
        ? wishes.map(personalWishCard).join('')
        : empty(
            '留一份只差密码就能打开的心愿',
            '对方能看见心愿名称，具体内容仍由你掌握。',
            'new-personal-wish',
            '许下第一份心愿',
          ),
    ),
  ]
}
